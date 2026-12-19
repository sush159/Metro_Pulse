import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:accessible_transit/main.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('keeps each voice question open for up to 6 seconds', () {
    expect(voiceListenDuration, const Duration(seconds: 6));
    expect(voiceSilenceDuration, const Duration(seconds: 6));
  });

  group('shouldAnnounceGetOff', () {
    test('alerts at or inside 300 meters with usable GPS accuracy', () {
      expect(
        shouldAnnounceGetOff(distanceMeters: 300, accuracyMeters: 20),
        isTrue,
      );
      expect(
        shouldAnnounceGetOff(distanceMeters: 299, accuracyMeters: 100),
        isTrue,
      );
    });

    test('does not alert too early or on a poor location fix', () {
      expect(
        shouldAnnounceGetOff(distanceMeters: 301, accuracyMeters: 20),
        isFalse,
      );
      expect(
        shouldAnnounceGetOff(distanceMeters: 100, accuracyMeters: 101),
        isFalse,
      );
    });
  });

  group('parseConfirmationAnswer', () {
    test('recognizes common affirmative speech', () {
      for (final phrase in <String>[
        'yes',
        'Yeah, that is right',
        'yep',
        'correct',
        'confirm',
        'okay',
      ]) {
        expect(
          parseConfirmationAnswer(phrase),
          ConfirmationAnswer.yes,
          reason: phrase,
        );
      }
    });

    test('recognizes common negative speech', () {
      for (final phrase in <String>['no', 'nope', 'that is wrong']) {
        expect(
          parseConfirmationAnswer(phrase),
          ConfirmationAnswer.no,
          reason: phrase,
        );
      }
    });

    test('uses the first answer word and rejects unrelated words', () {
      expect(parseConfirmationAnswer('yes, no, wait'), ConfirmationAnswer.yes);
      expect(parseConfirmationAnswer('no, yes, wait'), ConfirmationAnswer.no);
      expect(
        parseConfirmationAnswer('yesterday'),
        ConfirmationAnswer.unrecognized,
      );
      expect(parseConfirmationAnswer(''), ConfirmationAnswer.unrecognized);
    });

    test('recognizes Telugu yes and no answers', () {
      expect(parseConfirmationAnswer('అవును'), ConfirmationAnswer.yes);
      expect(parseConfirmationAnswer('సరే'), ConfirmationAnswer.yes);
      expect(parseConfirmationAnswer('కాదు'), ConfirmationAnswer.no);
      expect(parseConfirmationAnswer('వద్దు'), ConfirmationAnswer.no);
    });
  });

  group('Telugu voice content', () {
    test('translates the welcome and route-confirmation prompts', () {
      expect(
        teluguSpeechText(
          'Welcome to Metro Pulse. Single tap to select destination. Double '
          'tap for AI assistance mode. Long press to reset.',
        ),
        contains('మెట్రో పల్స్‌కు స్వాగతం'),
      );
      expect(
        teluguSpeechText(
          'Found 3 buses heading to Charminar: Bus 23C, Bus 9M, and Bus 65. '
          'Would you like to confirm Bus 23C? Say Yes to confirm, or say Map to '
          'get walking directions.',
        ),
        contains('నిర్ధారించడానికి అవును అని చెప్పండి'),
      );
      expect(
        teluguSpeechText(
          'Your destination, Charminar, is about 300 meters away. Please get '
          'ready to get off the bus.',
        ),
        contains('బస్సు దిగడానికి సిద్ధంగా ఉండండి'),
      );
    });

    test('recognizes Telugu walking-direction requests', () {
      expect(isNavigationRequest('నడక దిశలు చూపించు'), isTrue);
    });
  });

  group('parseSuggestedRoutes', () {
    test('accepts exactly three distinct route labels', () {
      expect(parseSuggestedRoutes('{"routes":["23C","9M","65"]}'), <String>[
        '23C',
        '9M',
        '65',
      ]);
    });

    test('rejects incomplete or duplicate route suggestions', () {
      expect(
        () => parseSuggestedRoutes('{"routes":["23C","9M"]}'),
        throwsFormatException,
      );
      expect(
        () => parseSuggestedRoutes('{"routes":["23C","23C","65"]}'),
        throwsFormatException,
      );
    });
  });

  group('isSpeechNoInputError', () {
    test('recognizes normal silence and no-match events', () {
      expect(isSpeechNoInputError('error_no_match'), isTrue);
      expect(isSpeechNoInputError('error_speech_timeout'), isTrue);
      expect(isSpeechNoInputError('error_retry'), isTrue);
      expect(isSpeechNoInputError('error_permission'), isFalse);
      expect(isSpeechNoInputError('error_network'), isFalse);
    });
  });

  group('parseRouteNumber', () {
    test('extracts explicit route ids without mistaking unrelated numbers', () {
      expect(parseRouteNumber('Bus 12 is approaching'), 12);
      expect(parseRouteNumber('Take route number 204'), 204);
      expect(parseRouteNumber('I need stop 12'), isNull);
      expect(parseRouteNumber('bus 0'), isNull);
    });
  });

  group('bus route matching', () {
    test('selects a matching GTFS route and normalizes advertised names', () {
      expect(matchRouteOption('I want route 2C', <String>['2C', '8A']), '2C');
      expect(
        routeOptionsForStop(publishedRoutes: <String>['2C', '8A']),
        <String>['2C', '8A'],
      );
      expect(isTargetBusBeacon('Bus_2C', '2C'), isTrue);
      expect(isTargetBusBeacon('Bus_8A', '2C'), isFalse);
    });

    test(
      'route selection is distinct from confirming travel on that route',
      () {
        expect(
          parseConfirmationAnswer('route 2C'),
          ConfirmationAnswer.unrecognized,
        );
        expect(parseConfirmationAnswer('yes'), ConfirmationAnswer.yes);
        expect(parseConfirmationAnswer('no'), ConfirmationAnswer.no);
      },
    );

    test(
      'alerts once at arrival threshold and resets at departure threshold',
      () {
        expect(
          updateBusBeaconProximity(isNear: false, rssi: -66),
          BusBeaconEvent.none,
        );
        expect(
          updateBusBeaconProximity(isNear: false, rssi: -65),
          BusBeaconEvent.arrived,
        );
        expect(
          updateBusBeaconProximity(isNear: true, rssi: -70),
          BusBeaconEvent.none,
        );
        expect(
          updateBusBeaconProximity(isNear: true, rssi: -80),
          BusBeaconEvent.departed,
        );
      },
    );
  });

  group('isNavigationRequest', () {
    test('requires an explicit map or directions request', () {
      expect(isNavigationRequest('map'), isTrue);
      expect(isNavigationRequest('start walking directions'), isTrue);
      expect(isNavigationRequest('yes'), isFalse);
      expect(isNavigationRequest('go to Charminar'), isFalse);
    });
  });

  group('formatStopRoutes', () {
    test('reports dataset route options without inventing a best route', () {
      expect(
        formatStopRoutes('Charminar', <String>['2C']),
        'Bus route 2C serves Charminar.',
      );
      expect(
        formatStopRoutes('Charminar', <String>[
          '1',
          '2',
          '3',
          '4',
          '5',
          '6',
          '7',
        ]),
        'The transit dataset lists 7 routes serving Charminar. '
        'Some listed routes are 1, 2, 3, and more.',
      );
    });
  });

  test(
    'bundled OpenCity GTFS route index maps Charminar to service routes',
    () async {
      final routeJson = await rootBundle.loadString(
        'assets/data/hyderabad_stop_routes.json',
      );
      final routeIndex = jsonDecode(routeJson) as Map<String, dynamic>;
      final charminarRoutes = routeIndex['RgqMpbyP'] as List<dynamic>;
      expect(charminarRoutes, contains('2C'));
      expect(charminarRoutes, contains('8A'));
    },
  );

  group('TransitBeaconPacket', () {
    test('decodes the little-endian company id and telemetry bytes', () {
      final packet = TransitBeaconPacket.tryParse(
        Uint8List.fromList(<int>[0xAA, 0xFF, 12, 0x01, 7, 3]),
      );
      expect(packet?.routeId, 12);
      expect(packet?.doorId, 1);
      expect(packet?.nextStopId, 7);
      expect(packet?.etaMinutes, 3);
    });

    test('rejects unrelated or malformed advertisement data', () {
      expect(
        TransitBeaconPacket.tryParse(
          Uint8List.fromList(<int>[0xAA, 0xFE, 12, 0x01, 7, 3]),
        ),
        isNull,
      );
      expect(
        TransitBeaconPacket.tryParse(
          Uint8List.fromList(<int>[0xAA, 0xFF, 12, 0x03, 7, 3]),
        ),
        isNull,
      );
    });
  });

  test('RSSI window smooths recent samples and evicts old samples', () {
    final window = RssiWindow(capacity: 2);
    expect(window.add(-60), -60);
    expect(window.add(-70), -65);
    expect(window.add(-80), -75);
    window.clear();
    expect(window.isNotEmpty, isFalse);
  });

  test('log-distance estimate uses the specified reference RSSI', () {
    expect(estimateDistanceMeters(-59), closeTo(1, 0.0001));
    expect(estimateDistanceMeters(-72), closeTo(4.4668, 0.001));
  });
}
