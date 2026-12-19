import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:csv/csv.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:geolocator/geolocator.dart';
import 'package:flutter_reactive_ble/flutter_reactive_ble.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:http/http.dart' as http;
import 'package:permission_handler/permission_handler.dart';
import 'package:speech_to_text/speech_recognition_error.dart';
import 'package:speech_to_text/speech_to_text.dart';
import 'package:vibration/vibration.dart';

const _geminiApiKey = String.fromEnvironment('GEMINI_API_KEY');
const _launchAnnouncement =
    'Welcome to Metro Pulse. Single tap to select destination. Double tap for '
    'AI assistance mode. Long press to reset.';
const _howToUseInstructions =
    'Single tap to select a destination or route. Double tap for AI assistance. '
    'Long press to reset.';
const _apiEndpoint =
    'https://generativelanguage.googleapis.com/v1beta/models/'
    'gemini-2.5-flash:generateContent';
const _manufacturerId = 0xFFAA;
const voiceListenDuration = Duration(seconds: 6);
const voiceSilenceDuration = Duration(seconds: 6);
const getOffAlertDistanceMeters = 300.0;
const maximumRideLocationAccuracyMeters = 100.0;

bool shouldAnnounceGetOff({
  required double distanceMeters,
  required double accuracyMeters,
  double thresholdMeters = getOffAlertDistanceMeters,
  double maximumAccuracyMeters = maximumRideLocationAccuracyMeters,
}) =>
    distanceMeters <= thresholdMeters &&
    accuracyMeters <= maximumAccuracyMeters;

int? parseRouteNumber(String text) {
  final patterns = <RegExp>[
    RegExp(
      r'\b(?:bus\s+)?(?:route|number|no\.?)\s*[:#-]?\s*(\d{1,3})\b',
      caseSensitive: false,
    ),
    RegExp(r'\bbus\s+(\d{1,3})\b', caseSensitive: false),
  ];
  for (final pattern in patterns) {
    final match = pattern.firstMatch(text);
    final route = int.tryParse(match?.group(1) ?? '');
    if (route != null && route > 0) return route;
  }
  return null;
}

String normalizeRouteLabel(String route) => route
    .toUpperCase()
    .replaceFirst(RegExp(r'^(?:BUS|ROUTE)[\s_-]*'), '')
    .replaceAll(RegExp(r'[\s_-]+'), '');

String? matchRouteOption(String transcript, Iterable<String> routeOptions) {
  final normalizedTranscript = normalizeRouteLabel(transcript);
  final candidates = routeOptions.toList()
    ..sort(
      (first, second) =>
          normalizeRouteLabel(second).length
              .compareTo(normalizeRouteLabel(first).length),
    );
  for (final route in candidates) {
    final normalizedRoute = normalizeRouteLabel(route);
    if (normalizedRoute.length >= 2 &&
        normalizedTranscript.contains(normalizedRoute)) {
      return route;
    }
  }
  return null;
}

List<String> routeOptionsForStop({required Iterable<String> publishedRoutes}) {
  return publishedRoutes.toSet().toList();
}

bool isTargetBusBeacon(String advertisementName, String targetRoute) =>
    normalizeRouteLabel(advertisementName) == normalizeRouteLabel(targetRoute);

enum BusBeaconEvent { none, arrived, departed }

BusBeaconEvent updateBusBeaconProximity({
  required bool isNear,
  required int rssi,
  int arrivalThreshold = -65,
  int departureThreshold = -80,
}) {
  if (!isNear && rssi >= arrivalThreshold) return BusBeaconEvent.arrived;
  if (isNear && rssi <= departureThreshold) return BusBeaconEvent.departed;
  return BusBeaconEvent.none;
}

class TransitBeaconPacket {
  const TransitBeaconPacket({
    required this.routeId,
    required this.doorId,
    required this.nextStopId,
    required this.etaMinutes,
  });

  final int routeId;
  final int doorId;
  final int nextStopId;
  final int etaMinutes;

  static TransitBeaconPacket? tryParse(Uint8List bytes) {
    if (bytes.length < 6 ||
        bytes[0] != (_manufacturerId & 0xFF) ||
        bytes[1] != ((_manufacturerId >> 8) & 0xFF)) {
      return null;
    }
    final routeId = bytes[2];
    final doorId = bytes[3];
    if (routeId == 0 || (doorId != 0x01 && doorId != 0x02)) return null;
    return TransitBeaconPacket(
      routeId: routeId,
      doorId: doorId,
      nextStopId: bytes[4],
      etaMinutes: bytes[5],
    );
  }
}

class RssiWindow {
  RssiWindow({this.capacity = 5}) : assert(capacity > 0);

  final int capacity;
  final List<int> _samples = <int>[];

  double add(int value) {
    _samples.add(value);
    if (_samples.length > capacity) _samples.removeAt(0);
    return average;
  }

  double get average => _samples.isEmpty
      ? double.nan
      : _samples.reduce((a, b) => a + b) / _samples.length;

  bool get isNotEmpty => _samples.isNotEmpty;

  void clear() => _samples.clear();
}

double estimateDistanceMeters(double rssi, {double referenceRssi = -59}) =>
    math.pow(10, (referenceRssi - rssi) / 20).toDouble();

class _GeminiApiException implements Exception {
  const _GeminiApiException(this.statusCode, this.detail);

  final int statusCode;
  final String detail;
}

enum ConfirmationAnswer { yes, no, unrecognized }

ConfirmationAnswer parseConfirmationAnswer(String transcript) {
  final teluguAnswer = RegExp(r'(అవును|సరే|ఖచ్చితంగా|కాదు|వద్దు)')
      .firstMatch(transcript);
  if (teluguAnswer != null) {
    return switch (teluguAnswer.group(0)) {
      'అవును' || 'సరే' || 'ఖచ్చితంగా' => ConfirmationAnswer.yes,
      _ => ConfirmationAnswer.no,
    };
  }
  final normalized = transcript
      .toLowerCase()
      .replaceAll(RegExp(r'[^a-z0-9]+'), ' ')
      .trim();
  final yesMatch = RegExp(
    r'\b(yes|yeah|yep|yup|confirm|confirmed|correct|right|okay|ok|sure|affirmative|'
    r'go ahead|start|that is right|that is correct)\b',
  ).firstMatch(normalized);
  final noMatch = RegExp(
    r'\b(no|nope|wrong|cancel|try again|incorrect|negative)\b',
  ).firstMatch(normalized);
  if (yesMatch == null && noMatch == null) {
    return ConfirmationAnswer.unrecognized;
  }
  if (yesMatch == null) return ConfirmationAnswer.no;
  if (noMatch == null) return ConfirmationAnswer.yes;
  return yesMatch.start < noMatch.start
      ? ConfirmationAnswer.yes
      : ConfirmationAnswer.no;
}

bool isNavigationRequest(String transcript) => RegExp(
  r'\b(map|maps|directions?|navigate|navigation|start walking)\b|'
  r'(మ్యాప్|దారి|నడక|దిశలు)',
  caseSensitive: false,
).hasMatch(transcript);

String _teluguDirection(String direction) => switch (direction.toLowerCase()) {
  'north' => 'ఉత్తరం',
  'northeast' => 'ఈశాన్యం',
  'east' => 'తూర్పు',
  'southeast' => 'ఆగ్నేయం',
  'south' => 'దక్షిణం',
  'southwest' => 'నైరుతి',
  'west' => 'పడమర',
  'northwest' => 'వాయువ్యం',
  _ => direction,
};

String teluguSpeechText(String english) {
  final text = english.trim();
  if (RegExp(r'[\u0C00-\u0C7F]').hasMatch(text)) return text;
  const fixedTranslations = <String, String>{
    _launchAnnouncement:
        'మెట్రో పల్స్‌కు స్వాగతం. గమ్యస్థానాన్ని ఎంచుకోవడానికి ఒకసారి తాకండి. '
        'ఏఐ సహాయం కోసం రెండుసార్లు తాకండి. రీసెట్ చేయడానికి ఎక్కువసేపు నొక్కండి.',
    _howToUseInstructions:
        'గమ్యస్థానం లేదా మార్గాన్ని ఎంచుకోవడానికి ఒకసారి తాకండి. ఏఐ సహాయం కోసం '
        'రెండుసార్లు తాకండి. రీసెట్ చేయడానికి ఎక్కువసేపు నొక్కండి.',
    'Please say your destination.': 'దయచేసి మీ గమ్యస్థానాన్ని చెప్పండి.',
    'Say yes to confirm, or say map to get walking directions.': 'నిర్ధారించడానికి అవును అని చెప్పండి. నడక దిశల కోసం మ్యాప్ అని చెప్పండి.',
    'Listening. Say a route number or map.':
        'వింటున్నాను. బస్సు మార్గం నంబర్ లేదా మ్యాప్ అని చెప్పండి.',
    'What would you like to know about your trip?':
        'మీ ప్రయాణం గురించి ఏమి తెలుసుకోవాలనుకుంటున్నారు?',
    'Starting GPS walking directions.':
        'జీపీఎస్ నడక దిశలను ప్రారంభిస్తున్నాను.',
    'Route reset. Metro Pulse ready.':
        'మార్గం రీసెట్ అయింది. మెట్రో పల్స్ సిద్ధంగా ఉంది.',
    'I did not hear anything. Tap once to try again.':
        'మీ మాట వినిపించలేదు. మళ్లీ ప్రయత్నించడానికి ఒకసారి తాకండి.',
    'I did not catch that. Tap once and try again.':
        'మీ మాట అర్థం కాలేదు. మళ్లీ ప్రయత్నించడానికి ఒకసారి తాకండి.',
    'I did not catch that. Please say yes or no.':
        'మీ మాట అర్థం కాలేదు. దయచేసి అవును లేదా కాదు అని చెప్పండి.',
    'I did not catch that. Please say yes or no again.':
        'మీ మాట అర్థం కాలేదు. దయచేసి మళ్లీ అవును లేదా కాదు అని చెప్పండి.',
    'Okay. Please say the bus stop name again.':
        'సరే. దయచేసి బస్ స్టాప్ పేరు మళ్లీ చెప్పండి.',
    'Route not confirmed. Please say your destination again.':
        'మార్గం నిర్ధారించబడలేదు. దయచేసి మీ గమ్యస్థానాన్ని మళ్లీ చెప్పండి.',
    'Your bus is here. Board now.': 'మీ బస్సు వచ్చింది. ఇప్పుడు ఎక్కండి.',
    'Please say yes or no again.': 'దయచేసి మళ్లీ అవును లేదా కాదు అని చెప్పండి.',
    'Turn on location and allow access to start GPS directions.':
        'జీపీఎస్ దిశలను ప్రారంభించడానికి లొకేషన్‌ను ఆన్ చేసి అనుమతి ఇవ్వండి.',
    'GPS did not respond. Move outdoors and say map to try again.':
        'జీపీఎస్ స్పందించలేదు. బయటకు వెళ్లి మళ్లీ మ్యాప్ అని చెప్పండి.',
    'I could not match that destination to a stop for walking directions.': 'నడక దిశల కోసం ఆ గమ్యస్థానానికి సంబంధించిన స్టాప్‌ను గుర్తించలేకపోయాను.',
    'Metro Pulse AI assistance. Tap once to ask a transit question.':
        'మెట్రో పల్స్ ఏఐ సహాయం. ప్రయాణం గురించి అడగడానికి ఒకసారి తాకండి.',
    'Destination selection. Tap once and say your destination.':
        'గమ్యస్థాన ఎంపిక. ఒకసారి తాకి మీ గమ్యస్థానాన్ని చెప్పండి.',
    'I did not catch that. Tap once and ask your question again.':
        'మీ మాట అర్థం కాలేదు. మళ్లీ ప్రశ్న అడగడానికి ఒకసారి తాకండి.',
    'Speech recognition is not available on this device.':
        'ఈ పరికరంలో మాటలను గుర్తించే సదుపాయం అందుబాటులో లేదు.',
    'Speech recognition is unavailable. Tap once and say yes or no.':
        'మాటలను గుర్తించే సదుపాయం అందుబాటులో లేదు. ఒకసారి తాకి అవును లేదా కాదు '
        'అని చెప్పండి.',
    'Gemini is not configured. Add a Gemini API key to suggest routes.':
        'జెమినై సెటప్ కాలేదు. బస్సు మార్గాలను సూచించడానికి జెమినై ఏపీఐ కీని '
        'జోడించండి.',
    'Gemini is not configured. Add a Gemini API key to use AI assistance.':
        'జెమినై సెటప్ కాలేదు. ఏఐ సహాయం కోసం జెమినై ఏపీఐ కీని జోడించండి.',
    'Gemini did not respond in time. Please try again.':
        'జెమినై నుంచి సమాధానం ఆలస్యమైంది. దయచేసి మళ్లీ ప్రయత్నించండి.',
    'Gemini rate limit reached. Please try again later.':
        'జెమినై వినియోగ పరిమితి చేరుకుంది. దయచేసి కొంతసేపటి తర్వాత ప్రయత్నించండి.',
    'Could not connect to Gemini.':
        'జెమినైకి కనెక్ట్ కాలేకపోయాను. ఇంటర్నెట్ కనెక్షన్‌ను తనిఖీ చేయండి.',
    'Could not reach Gemini.':
        'జెమినైని చేరుకోలేకపోయాను. ఇంటర్నెట్ కనెక్షన్‌ను తనిఖీ చేయండి.',
  };
  final fixed = fixedTranslations[text];
  if (fixed != null) return fixed;

  final charminarRoutes = RegExp(
    r'^Found 3 buses heading to (.+): Bus (.+), Bus (.+), and Bus (.+)\. '
    r'Would you like to confirm Bus (.+)\? Say Yes to confirm, or say Map to '
    r'get walking directions\.$',
  ).firstMatch(text);
  if (charminarRoutes != null) {
    return '${charminarRoutes[1]}కు వెళ్లే మూడు బస్సులు దొరికాయి: బస్సు '
        '${charminarRoutes[2]}, బస్సు ${charminarRoutes[3]}, బస్సు '
        '${charminarRoutes[4]}. బస్సు ${charminarRoutes[5]}ను నిర్ధారించాలా? '
        'నిర్ధారించడానికి అవును అని చెప్పండి. నడక దిశల కోసం మ్యాప్ అని చెప్పండి.';
  }
  final suggestedRoutes = RegExp(
    r'^Found 3 possible bus routes for (.+): Bus (.+), Bus (.+), and Bus '
    r'(.+)\. Would you like to confirm Bus (.+)\? Say Yes to confirm, or say '
    r'Map to get walking directions\.$',
  ).firstMatch(text);
  if (suggestedRoutes != null) {
    return '${suggestedRoutes[1]} కోసం మూడు సాధ్యమైన బస్సు మార్గాలు: '
        '${suggestedRoutes[2]}, ${suggestedRoutes[3]}, ${suggestedRoutes[4]}. '
        '${suggestedRoutes[5]} మార్గాన్ని నిర్ధారించాలా? నిర్ధారించడానికి అవును '
        'అని చెప్పండి. నడక దిశల కోసం మ్యాప్ అని చెప్పండి.';
  }
  final confirmedRoute = RegExp(
    r'^Bus (.+) confirmed\. Now scanning for approaching bus signals\.$',
  ).firstMatch(text);
  if (confirmedRoute != null) {
    return 'బస్సు మార్గం ${confirmedRoute[1]} నిర్ధారించబడింది. సమీపిస్తున్న '
        'బస్సు సంకేతాల కోసం ఇప్పుడు వెతుకుతున్నాను.';
  }
  final arrivalAlert = RegExp(
    r'^Your destination, (.+), is about 300 meters away\. Please get ready to '
    r'get off the bus\.$',
  ).firstMatch(text);
  if (arrivalAlert != null) {
    return 'మీ గమ్యస్థానమైన ${arrivalAlert[1]} సుమారు 300 మీటర్ల దూరంలో ఉంది. '
        'దయచేసి బస్సు దిగడానికి సిద్ధంగా ఉండండి.';
  }
  final genericTranslations = <(RegExp, String Function(Match))>[
    (
      RegExp(r'^Bus (.+) selected\. I will let you know when it arrives\.$'),
      (match) =>
          'బస్సు మార్గం ${match[1]} ఎంచుకోబడింది. బస్సు వచ్చినప్పుడు మీకు '
          'తెలియజేస్తాను.',
    ),
    (
      RegExp(
        r'^Would you like to confirm Bus (.+)\? Say Yes to confirm, or '
        r'say Map to get walking directions\.$',
      ),
      (match) =>
          'బస్సు ${match[1]}ను నిర్ధారించాలా? అవును అని చెప్పండి లేదా నడక దిశల '
          'కోసం మ్యాప్ అని చెప్పండి.',
    ),
    (
      RegExp(
        r'^Would you like to travel on bus route (.+)\? Say yes to start '
        r'tracking this bus, or no to choose another route\.$',
      ),
      (match) =>
          'బస్సు మార్గం ${match[1]}లో ప్రయాణించాలనుకుంటున్నారా? ఈ బస్సును '
          'ట్రాక్ చేయడానికి అవును అని, మరో మార్గాన్ని ఎంచుకోవడానికి కాదు అని '
          'చెప్పండి.',
    ),
    (
      RegExp(
        r'^Please say Yes to confirm Bus (.+), or say Map to get walking '
        r'directions\.$',
      ),
      (match) =>
          'బస్సు ${match[1]}ను నిర్ధారించడానికి అవును అని చెప్పండి లేదా నడక '
          'దిశల కోసం మ్యాప్ అని చెప్పండి.',
    ),
    (
      RegExp(r'^I heard (.+)\. Is that correct\? Please say yes or no\.$'),
      (match) =>
          'మీరు చెప్పింది ${match[1]}. అది సరైనదేనా? దయచేసి అవును లేదా కాదు '
          'అని చెప్పండి.',
    ),
    (
      RegExp(
        r'^You have arrived at (.+)\. I will alert you when your bus '
        r'arrives\.$',
      ),
      (match) =>
          'మీరు ${match[1]} చేరుకున్నారు. మీ బస్సు వచ్చినప్పుడు మీకు '
          'తెలియజేస్తాను.',
    ),
    (
      RegExp(r'^You have arrived at (.+)\.$'),
      (match) => 'మీరు ${match[1]} చేరుకున్నారు.',
    ),
    (
      RegExp(r'^Your destination, (.+), is about 300 meters away\.$'),
      (match) => 'మీ గమ్యస్థానమైన ${match[1]} సుమారు 300 మీటర్ల దూరంలో ఉంది.',
    ),
    (
      RegExp(
        r'^I could not match that to a Hyderabad bus stop\. Please say '
        r'the bus stop name, for example, Charminar\.$',
      ),
      (_) =>
          'ఆ పేరుతో హైదరాబాద్ బస్ స్టాప్‌ను గుర్తించలేకపోయాను. దయచేసి బస్ '
          'స్టాప్ పేరు చెప్పండి. ఉదాహరణకు, చార్మినార్.',
    ),
    (
      RegExp(r'^Bus route (.+) serves (.+)\.$'),
      (match) => 'బస్సు మార్గం ${match[1]} ${match[2]}కు వెళ్తుంది.',
    ),
    (
      RegExp(
        r'^Continue generally (.+) toward (.+)\. The bus stop is about '
        r'(\d+) meters away in a straight line\. Stay on a safe accessible '
        r'path\.$',
      ),
      (match) =>
          '${_teluguDirection(match[1]!)} వైపు కొనసాగండి. బస్ స్టాప్ సుమారు '
          '${match[3]} మీటర్ల దూరంలో ఉంది. సురక్షితమైన, అందుబాటులో ఉన్న '
          'మార్గంలో వెళ్లండి.',
    ),
    (
      RegExp(
        r'^You are very close to (.+)\. Waiting for a more accurate GPS fix '
        r'before confirming arrival\.$',
      ),
      (match) =>
          'మీరు ${match[1]}కు చాలా దగ్గరలో ఉన్నారు. చేరుకున్నట్లు '
          'నిర్ధారించడానికి మెరుగైన జీపీఎస్ సమాచారం కోసం వేచి ఉన్నాను.',
    ),
    (
      RegExp(
        r'^GPS accuracy is (\d+) meters\. Move to an open area and tap once '
        r'to retry for a better location fix\.$',
      ),
      (match) =>
          'జీపీఎస్ ఖచ్చితత్వం ${match[1]} మీటర్లు. మెరుగైన లొకేషన్ కోసం '
          'బయటకు వెళ్లి మళ్లీ ప్రయత్నించండి.',
    ),
    (
      RegExp(r'^Approaching (.+)\. Get ready to get off\.$'),
      (match) => '${match[1]} సమీపిస్తోంది. దిగడానికి సిద్ధంగా ఉండండి.',
    ),
    (
      RegExp(r'^Bus routes serving (.+) are (.+)\.$'),
      (match) => '${match[1]}కు వెళ్లే బస్సు మార్గాలు ${match[2]}.',
    ),
    (
      RegExp(r'^The transit dataset does not list bus routes for (.+)\.$'),
      (match) => 'రవాణా డేటాలో ${match[1]}కు బస్సు మార్గాలు లేవు.',
    ),
    (
      RegExp(
        r'^The transit dataset lists (\d+) routes serving (.+)\. Some listed '
        r'routes are (.+), and more\.$',
      ),
      (match) =>
          'రవాణా డేటాలో ${match[2]}కు ${match[1]} బస్సు మార్గాలు ఉన్నాయి. '
          'వాటిలో కొన్ని ${match[3]} మరియు మరిన్ని.',
    ),
    (
      RegExp(
        r'^Bus (.+) confirmed\. Now scanning for approaching bus signals\.$',
      ),
      (match) =>
          'బస్సు మార్గం ${match[1]} నిర్ధారించబడింది. సమీపిస్తున్న బస్సు '
          'సంకేతాల కోసం ఇప్పుడు వెతుకుతున్నాను.',
    ),
  ];
  for (final (pattern, translate) in genericTranslations) {
    if (pattern.hasMatch(text)) {
      return text.replaceFirstMapped(pattern, translate);
    }
  }
  if (text.startsWith('Start walking generally ')) {
    final match = RegExp(
      r'^Start walking generally (.+) toward (.+)\. The stop is about '
      r'(\d+) meters away in a straight line\. Stay on a safe, accessible '
      r'footpath and use caution at crossings\. GPS gives the direction and '
      r'distance, not sidewalk turn-by-turn instructions\.$',
    ).firstMatch(text);
    if (match != null) {
      return 'సాధారణంగా ${_teluguDirection(match[1]!)} వైపు నడవండి. '
          '${match[2]} స్టాప్ సుమారు ${match[3]} మీటర్ల సరళరేఖ దూరంలో ఉంది. '
          'సురక్షితమైన, అందుబాటులో ఉన్న కాలిబాటలో నడవండి. రోడ్డు దాటేటప్పుడు '
          'జాగ్రత్తగా ఉండండి. జీపీఎస్ దిశ మరియు దూరాన్ని మాత్రమే చూపుతుంది; '
          'కాలిబాట మార్గదర్శకత్వం ఇవ్వదు.';
    }
  }
  final gpsGuidanceStart = RegExp(
    r'^Starting GPS walking guidance from your current location to (.+)\. '
    r'I will announce compass direction and straight-line distance\.$',
  ).firstMatch(text);
  if (gpsGuidanceStart != null) {
    return 'మీ ప్రస్తుత జీపీఎస్ లొకేషన్ నుంచి ${gpsGuidanceStart[1]}కు నడక '
        'దిశలను ప్రారంభిస్తున్నాను. దిక్సూచి దిశను మరియు సరళరేఖ దూరాన్ని '
        'వాయిస్‌లో తెలియజేస్తాను.';
  }
  final confirmedDestination = RegExp(
    r'^(.+) confirmed\. (.+) (Would you like to travel on route (.+)\? Say '
    r'yes to confirm route tracking\.|Say a route number if you want to travel '
    r'on one of these routes\. I will ask you to confirm before tracking it\.) '
    r'(Starting GPS walking directions\.|Tap once and say map to start GPS '
    r'walking directions\.)$',
  ).firstMatch(text);
  if (confirmedDestination != null) {
    final routePrompt = confirmedDestination[3]!.startsWith('Would you like')
        ? 'రూట్ ${confirmedDestination[4]}లో ప్రయాణించాలనుకుంటున్నారా? రూట్ '
              'ట్రాకింగ్ ప్రారంభించడానికి అవును అని చెప్పండి.'
        : 'ఈ మార్గాల్లో ప్రయాణించాలంటే బస్సు నంబర్ చెప్పండి. ట్రాకింగ్‌కు ముందు '
              'నిర్ధారణ అడుగుతాను.';
    final navigationPrompt = confirmedDestination[5]!.startsWith('Starting')
        ? 'జీపీఎస్ నడక దిశలను ప్రారంభిస్తున్నాను.'
        : 'జీపీఎస్ నడక దిశల కోసం ఒకసారి తాకి మ్యాప్ అని చెప్పండి.';
    return '${confirmedDestination[1]} నిర్ధారించబడింది. '
        '${teluguSpeechText(confirmedDestination[2]!)} '
        '$routePrompt $navigationPrompt';
  }

  return 'క్షమించండి, ఒక సమస్య ఏర్పడింది. దయచేసి మళ్లీ ప్రయత్నించండి.';
}

bool isRouteQuery(String transcript) => RegExp(
  r'\b(bus|buses|route|routes|which|take me|travel to|go to)\b',
  caseSensitive: false,
).hasMatch(transcript);

bool isSpeechNoInputError(String error) {
  final normalized = error.toLowerCase().replaceAll('-', '_');
  return normalized.contains('error_no_match') ||
      normalized.contains('no_match') ||
      normalized.contains('error_speech_timeout') ||
      normalized.contains('speech_timeout') ||
      normalized.contains('error_retry');
}

List<String> parseSuggestedRoutes(String response) {
  final decoded = jsonDecode(response);
  if (decoded is! Map<String, dynamic> || decoded['routes'] is! List) {
    throw const FormatException('Gemini did not return a route list.');
  }
  final routes = (decoded['routes'] as List)
      .whereType<String>()
      .map((route) => normalizeRouteLabel(route.trim()))
      .where((route) => route.isNotEmpty)
      .toList();
  if (routes.length != 3 ||
      routes.map((route) => route.toLowerCase()).toSet().length != 3) {
    throw const FormatException(
      'Gemini must return exactly three distinct route labels.',
    );
  }
  return routes;
}

String formatStopRoutes(
  String stopName,
  List<String> routes, {
  int previewCount = 3,
}) {
  if (routes.isEmpty) {
    return 'The transit dataset does not list bus routes for $stopName.';
  }
  final routeList = routes.take(previewCount).join(', ');
  if (routes.length == 1) return 'Bus route $routeList serves $stopName.';
  if (routes.length <= previewCount) {
    return 'Bus routes serving $stopName are $routeList.';
  }
  return 'The transit dataset lists ${routes.length} routes serving '
      '$stopName. Some listed routes are $routeList, and more.';
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
  runApp(const AccessibleTransitApp());
}

class AccessibleTransitApp extends StatelessWidget {
  const AccessibleTransitApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Metro Pulse',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        brightness: Brightness.dark,
        scaffoldBackgroundColor: Colors.black,
        colorScheme: ColorScheme.fromSeed(
          seedColor: Colors.yellow,
          brightness: Brightness.dark,
        ),
        useMaterial3: true,
      ),
      home: const TransitHomePage(),
    );
  }
}

class TransitHomePage extends StatefulWidget {
  const TransitHomePage({super.key});

  @override
  State<TransitHomePage> createState() => _TransitHomePageState();
}

class _TransitHomePageState extends State<TransitHomePage>
    with WidgetsBindingObserver, SingleTickerProviderStateMixin {
  final FlutterTts _tts = FlutterTts();
  final SpeechToText _speech = SpeechToText();
  late final FlutterReactiveBle _ble = FlutterReactiveBle();
  Future<void> _speechQueue = Future<void>.value();
  Future<bool>? _speechInitialization;

  StreamSubscription<DiscoveredDevice>? _scanSubscription;
  StreamSubscription<Position>? _positionSubscription;
  late final AnimationController _listeningAnimationController;
  List<_BusStop> _busStops = <_BusStop>[];
  Map<String, List<String>> _routesByStopId = <String, List<String>>{};
  _BusStop? _pendingStop;
  _BusStop? _targetStop;
  String? _pendingDestination;
  int? _pendingRoute;
  List<String> _pendingRouteOptions = <String>[];
  String? _targetRoute;
  String? _pendingRouteConfirmation;
  int? _targetRouteId;
  String _status = 'Metro Pulse ready.';
  bool _aiMode = false;
  bool _isListening = false;
  bool _isScanning = false;
  bool _isThinking = false;
  bool _useTelugu = false;
  bool _hasArrivedAtStop = false;
  bool _navigationStarted = false;
  bool _hasAnnouncedInitialDirection = false;
  bool _targetBeaconIsNear = false;
  bool _busArrivalAnnounced = false;
  bool _getOffAlertAnnounced = false;
  bool _confirmationHandled = false;
  int _confirmationNoMatchRetries = 0;
  int _nextDistanceMilestone = 50;
  int _sessionGeneration = 0;

  static const Color _accent = Color(0xFFFFD700);
  static const Color _background = Color(0xFF000000);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _listeningAnimationController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 750),
    );
    unawaited(_loadBusStops());
    _initializeSpeechOutput();
  }

  Future<void> _loadBusStops() async {
    try {
      final contents = await rootBundle.loadString(
        'assets/data/hyderabad_bus_stops.csv',
      );
      final rows = const CsvToListConverter(shouldParseNumbers: false)
          .convert(contents);
      final stops = <_BusStop>[];
      for (final row in rows.skip(1)) {
        if (row.length < 5) continue;
        final latitude = double.tryParse(row[3].toString());
        final longitude = double.tryParse(row[4].toString());
        if (latitude == null ||
            longitude == null ||
            latitude < -90 ||
            latitude > 90 ||
            longitude < -180 ||
            longitude > 180) {
          continue;
        }
        stops.add(
          _BusStop(
            id: row[0].toString(),
            name: row[1].toString(),
            latitude: latitude,
            longitude: longitude,
          ),
        );
      }
      if (stops.isEmpty) {
        throw const FormatException('No valid bus stops were found.');
      }
      final routes = <String, List<String>>{};
      try {
        final routeJson = await rootBundle.loadString(
          'assets/data/hyderabad_stop_routes.json',
        );
        final decodedRoutes = jsonDecode(routeJson);
        if (decodedRoutes is! Map<String, dynamic>) {
          throw const FormatException('The Hyderabad route index is invalid.');
        }
        for (final entry in decodedRoutes.entries) {
          final value = entry.value;
          if (value is List) {
            routes[entry.key] = value.whereType<String>().toList();
          }
        }
      } catch (error) {
        _updateStatus(
          'Bus route data could not be loaded. Stop navigation remains available. '
          '$error',
        );
      }
      if (mounted) {
        setState(() {
          _busStops = stops;
          _routesByStopId = routes;
        });
      }
    } catch (error) {
      _updateStatus('Hyderabad bus-stop data could not be loaded: $error');
    }
  }

  Future<void> _initializeSpeechOutput() async {
    try {
      await _tts.setLanguage(_useTelugu ? 'te-IN' : 'en-US');
      await _tts.setSpeechRate(0.38);
      await _tts.setVolume(1.0);
      await _tts.awaitSpeakCompletion(true);
      await _tts.speak(_launchAnnouncement);
    } catch (error) {
      _updateStatus('Speech output could not be initialized: $error');
    }
  }

  Future<bool> _ensureSpeechInitialized() {
    return _speechInitialization ??= _speech.initialize(
      onError: _handleSpeechError,
      onStatus: _handleSpeechStatus,
      finalTimeout: voiceSilenceDuration,
    );
  }

  Future<void> _setVoiceLanguage(bool useTelugu) async {
    if (_useTelugu == useTelugu) return;
    if (_isListening) {
      await _speech.stop();
      if (mounted) setState(() => _isListening = false);
      _stopListeningAnimation();
    }

    if (useTelugu) {
      try {
        final availableVoices = await _tts.getLanguages;
        final hasTeluguVoice =
            availableVoices is List &&
            availableVoices.any(
              (language) =>
                  language.toString().toLowerCase().replaceAll('_', '-') ==
                  'te-in',
            );
        if (!hasTeluguVoice) {
          await _reportError(
            'Telugu text-to-speech is not installed. Install a Telugu voice in '
            'your device text-to-speech settings, then try again.',
          );
          return;
        }

        final speechAvailable = await _ensureSpeechInitialized();
        final availableSpeechLocales = speechAvailable
            ? await _speech.locales()
            : const <LocaleName>[];
        final hasTeluguRecognition = availableSpeechLocales.any(
          (locale) =>
              locale.localeId.toLowerCase().replaceAll('_', '-') == 'te-in',
        );
        if (!hasTeluguRecognition) {
          await _reportError(
            'Telugu speech recognition is not available. Install Telugu '
            'speech recognition in your device settings, then try again.',
          );
          return;
        }
        await _tts.setLanguage('te-IN');
      } catch (error) {
        await _reportError('Could not enable Telugu voice support: $error');
        return;
      }
    } else {
      await _tts.setLanguage('en-US');
    }

    if (!mounted) return;
    setState(() {
      _useTelugu = useTelugu;
      _status = useTelugu
          ? 'తెలుగు వాయిస్ ఎంచుకోబడింది.'
          : 'English voice selected.';
    });
    await _speak(
      useTelugu
          ? 'తెలుగు వాయిస్ ఎంచుకోబడింది. ఇకపై తెలుగు మాట్లాడతాను.'
          : 'English voice selected. I will speak English now.',
    );
  }

  void _handleSpeechStatus(String status) {
    if ((status == 'done' || status == 'notListening') && mounted) {
      setState(() => _isListening = false);
      _stopListeningAnimation();
    }
  }

  void _handleSpeechError(SpeechRecognitionError error) {
    if (!mounted) return;
    _stopListeningAnimation();
    setState(() => _isListening = false);
    if (isSpeechNoInputError(error.errorMsg)) {
      if (_pendingStop != null && !_confirmationHandled) {
        unawaited(_handleConfirmationSpeechError(error.errorMsg));
      } else {
        _updateStatus('I did not hear anything. Tap once to try again.');
      }
      return;
    }
    final message = _speechErrorMessage(error.errorMsg);
    if (error.permanent) {
      unawaited(_reportError(message));
    } else {
      _updateStatus(message);
    }
  }

  Future<void> _onSingleTap() async {
    if (_aiMode) {
      await _askAssistant();
    } else {
      await _startNavigationInput();
    }
  }

  Future<void> _onDoubleTap() async {
    setState(() {
      _aiMode = !_aiMode;
      _status = _aiMode
          ? 'Metro Pulse AI assistance. Tap once to ask a transit question.'
          : 'Destination selection. Tap once and say your destination.';
    });
    await _speak(_status);
  }

  Future<void> _startNavigationInput({bool speakPrompt = true}) async {
    if (_isListening || _isThinking) return;
    final awaitingRouteConfirmation = _pendingRouteConfirmation != null;
    final awaitingNavigationRequest =
        _targetStop != null && !_navigationStarted;

    final permission = await Permission.microphone.request();
    if (!permission.isGranted) {
      await _reportError(
        'Microphone permission is required to hear the bus stop name.',
      );
      return;
    }

    try {
      final available = await _ensureSpeechInitialized();
      if (!available) {
        await _reportError(
          'Speech recognition is not available on this device.',
        );
        return;
      }

      setState(() {
        _isListening = true;
        _status = awaitingRouteConfirmation
            ? 'Listening for yes or no to confirm route tracking.'
            : awaitingNavigationRequest
            ? 'Listening for a route selection or map request.'
            : 'Listening for a destination.';
      });
      _listeningAnimationController.repeat(reverse: true);
      unawaited(_vibrate(90, 255));
      if (speakPrompt) {
        await _speak(
          awaitingRouteConfirmation
              ? 'Say yes to confirm, or say map to get walking directions.'
              : awaitingNavigationRequest
              ? 'Listening. Say a route number or map.'
              : 'Please say your destination.',
        );
      }
      var finalResultHandled = false;
      await _speech.listen(
        listenOptions: SpeechListenOptions(
          listenFor: voiceListenDuration,
          pauseFor: voiceSilenceDuration,
          localeId: _useTelugu ? 'te_IN' : 'en_IN',
          listenMode: ListenMode.dictation,
          partialResults: true,
          contextualPhrases: const <String>[
            'bus stop',
            'how to use',
            'destination',
            'route',
            'yes',
            'no',
            'map',
            'directions',
          ],
        ),
        onResult: (result) {
          if (!mounted) return;
          if (result.finalResult) {
            if (finalResultHandled) return;
            finalResultHandled = true;
            unawaited(
              _stopListeningBefore(
                () => _handleNavigationSpeech(result.recognizedWords),
              ),
            );
          } else if (result.recognizedWords.trim().isNotEmpty) {
            setState(() => _status = 'I heard: ${result.recognizedWords}');
          }
        },
      );
    } catch (error) {
      if (mounted) setState(() => _isListening = false);
      _stopListeningAnimation();
      await _reportError('Could not start speech recognition: $error');
    }
  }

  Future<void> _handleNavigationSpeech(String words) async {
    _stopListeningAnimation();
    final phrase = words.trim();
    final normalized = _normalize(phrase);
    if (normalized.isEmpty) {
      _updateStatus('I did not catch that. Tap once and try again.');
      await _speak(_status);
      return;
    }

    if (normalized.contains('how to use') ||
        normalized == 'help' ||
        normalized.contains('instructions')) {
      setState(() {
        _isListening = false;
        _status = _howToUseInstructions;
      });
      await _speak(_howToUseInstructions);
      return;
    }

    final pendingRoute = _pendingRouteConfirmation;
    if (pendingRoute != null) {
      final confirmation = parseConfirmationAnswer(normalized);
      if (confirmation == ConfirmationAnswer.yes) {
        final routeId = _pendingRoute;
        _pendingRouteConfirmation = null;
        _pendingRoute = null;
        _pendingStop = null;
        _pendingRouteOptions = <String>[];
        await _speak(
          'Bus $pendingRoute confirmed. Now scanning for approaching bus '
          'signals.',
        );
        await _selectBeaconRoute(
          pendingRoute,
          announce: false,
          routeId: routeId,
        );
        return;
      }
      if (isNavigationRequest(phrase)) {
        final destinationStop = _targetStop ?? _pendingStop;
        _pendingRouteConfirmation = null;
        _pendingRoute = null;
        _pendingStop = null;
        if (destinationStop == null) {
          await _reportError(
            'I could not match that destination to a stop for walking '
            'directions.',
          );
        } else {
          _targetStop = destinationStop;
          await _beginWalkingGuidance(destinationStop);
        }
        return;
      }
      if (confirmation == ConfirmationAnswer.no) {
        _pendingRouteConfirmation = null;
        _pendingRoute = null;
        _pendingStop = null;
        _pendingDestination = null;
        _pendingRouteOptions = <String>[];
        _targetStop = null;
        await _speak('Route not confirmed. Please say your destination again.');
        await _startNavigationInput(speakPrompt: false);
        return;
      }
      final alternateRoute = matchRouteOption(phrase, _pendingRouteOptions);
      if (alternateRoute != null) {
        _pendingRouteConfirmation = alternateRoute;
        _pendingRoute = int.tryParse(normalizeRouteLabel(alternateRoute));
        await _speak(
          'Would you like to confirm Bus $alternateRoute? Say Yes to confirm, '
          'or say Map to get walking directions.',
        );
      } else {
        await _speak(
          'Please say Yes to confirm Bus $pendingRoute, or say Map to get '
          'walking directions.',
        );
      }
      await _startNavigationInput(speakPrompt: false);
      return;
    }

    final confirmedStop = _targetStop;
    if (confirmedStop != null && !_navigationStarted && _pendingStop == null) {
      final selectedRoute = matchRouteOption(
        phrase,
        routeOptionsForStop(
          publishedRoutes:
              _routesByStopId[confirmedStop.id] ?? const <String>[],
        ),
      );
      if (selectedRoute != null) {
        await _askRouteTravelConfirmation(selectedRoute);
      }
      if (isNavigationRequest(phrase)) {
        await _beginWalkingGuidance(confirmedStop);
      }
      return;
    }

    if (_targetStop == null && _pendingStop == null) {
      await _prepareDestinationRoutes(phrase);
      return;
    }

    if (_pendingStop != null) {
      final confirmation = parseConfirmationAnswer(normalized);
      if (confirmation == ConfirmationAnswer.yes) {
        if (_confirmationHandled) return;
        _confirmationHandled = true;
        await _speech.stop();
        await _positionSubscription?.cancel();
        _positionSubscription = null;
        await _stopBeaconScan();
        final selectedStop = _pendingStop!;
        final selectedRoutes =
            _routesByStopId[selectedStop.id] ?? const <String>[];
        final selectableRoutes = routeOptionsForStop(
          publishedRoutes: selectedRoutes,
        );
        setState(() {
          _pendingStop = null;
          _targetStop = selectedStop;
          _targetRoute = null;
          _targetRouteId = null;
          _navigationStarted = false;
          _hasArrivedAtStop = false;
          _nextDistanceMilestone = 50;
          _isListening = false;
          _status = formatStopRoutes(selectedStop.name, selectedRoutes);
        });
        final requestedNavigation = isNavigationRequest(phrase);
        final autoSelectedRoute = selectableRoutes.length == 1
            ? selectableRoutes.single
            : null;
        final routePrompt = selectableRoutes.length == 1
            ? 'Would you like to travel on route ${selectableRoutes.single}? '
                  'Say yes to confirm route tracking.'
            : 'Say a route number if you want to travel on one of these routes. '
                  'I will ask you to confirm before tracking it.';
        final navigationPrompt = requestedNavigation
            ? 'Starting GPS walking directions.'
            : 'Tap once and say map to start GPS walking directions.';
        await _speak(
          '${selectedStop.name} confirmed. '
          '${formatStopRoutes(selectedStop.name, selectedRoutes)} '
          '$routePrompt $navigationPrompt',
        );
        await _vibrateForStopSelection();
        if (autoSelectedRoute != null) {
          await _askRouteTravelConfirmation(autoSelectedRoute);
        }
        if (requestedNavigation) {
          await _beginWalkingGuidance(selectedStop);
        }
        return;
      }
      if (confirmation == ConfirmationAnswer.no) {
        _confirmationHandled = true;
        await _speech.stop();
        setState(() {
          _pendingStop = null;
          _isListening = false;
          _status = 'Listening for the correct bus stop name.';
        });
        _stopListeningAnimation();
        await _speak('Okay. Please say the bus stop name again.');
        await _startNavigationInput(speakPrompt: false);
        return;
      }
      await _askStopConfirmation(_pendingStop!);
      return;
    }

    final allRoutes = _targetStop == null
        ? _routesByStopId.values.expand((routes) => routes).toSet()
        : routeOptionsForStop(
            publishedRoutes:
                _routesByStopId[_targetStop!.id] ?? const <String>[],
          );
    final selectedRoute = matchRouteOption(phrase, allRoutes);
    final spokenRoute = parseRouteNumber(phrase);
    if (selectedRoute != null || spokenRoute != null) {
      await _askRouteTravelConfirmation(
        selectedRoute ?? spokenRoute.toString(),
      );
      return;
    }

    if (_busStops.isEmpty) {
      await _reportError(
        'Hyderabad bus-stop data is still loading. Please try again shortly.',
      );
      return;
    }

    final selectedStop = _matchBusStop(phrase);
    if (selectedStop == null) {
      setState(() {
        _isListening = false;
        _status =
            'I could not match that to a Hyderabad bus stop. Please say the '
            'bus stop name, for example, Charminar.';
      });
      await _speak(_status);
      return;
    }

    setState(() {
      _isListening = false;
      _pendingStop = selectedStop;
      _confirmationHandled = false;
      _status = 'DID YOU MEAN\n${selectedStop.name}?';
    });
    await _askStopConfirmation(selectedStop);
  }

  Future<void> _prepareDestinationRoutes(String spokenDestination) async {
    final generation = _sessionGeneration;
    final destination = spokenDestination.trim();
    if (destination.isEmpty) return;

    final isCharminar =
        destination.toLowerCase().contains('charminar') ||
        destination.contains('చార్మినార్');
    final selectedStop = isCharminar
        ? _matchBusStop('Charminar')
        : _matchBusStop(destination);
    setState(() {
      _pendingDestination = isCharminar
          ? 'Charminar'
          : selectedStop?.name ?? destination;
      _pendingStop = selectedStop;
      _targetStop = selectedStop;
      _pendingRouteOptions = <String>[];
      _pendingRouteConfirmation = null;
      _pendingRoute = null;
      _targetRoute = null;
      _targetRouteId = null;
      _navigationStarted = false;
      _hasArrivedAtStop = false;
    });

    if (isCharminar) {
      const routes = <String>['23C', '9M', '65'];
      setState(() {
        _pendingRouteOptions = routes;
        _pendingRouteConfirmation = routes.first;
        _pendingRoute = 0x17;
        _status = 'Confirm Bus 23C for Charminar.';
      });
      await _speak(
        'Found 3 buses heading to Charminar: Bus 23C, Bus 9M, and Bus 65. '
        'Would you like to confirm Bus 23C? Say Yes to confirm, or say Map to '
        'get walking directions.',
      );
      await _startNavigationInput(speakPrompt: false);
      return;
    }

    if (_geminiApiKey.trim().isEmpty) {
      await _reportError(
        'Gemini is not configured. Add a Gemini API key to suggest routes.',
      );
      return;
    }

    setState(() {
      _isThinking = true;
      _status = 'Finding route options for ${_pendingDestination!}.';
    });
    try {
      final response = await _generateGeminiContent(
        systemPrompt:
            'Suggest exactly three plausible Hyderabad public bus route labels '
            'for the destination provided. Return only a JSON object with a '
            'routes array containing exactly three distinct short strings. '
            'Do not include explanations or claim that these assignments are '
            'verified or live.',
        userPrompt: _pendingDestination!,
        timeout: const Duration(seconds: 30),
        jsonResponse: true,
      );
      if (!mounted || generation != _sessionGeneration) return;
      final routes = parseSuggestedRoutes(response);
      final selectedRoute = routes.first;
      setState(() {
        _isThinking = false;
        _pendingRouteOptions = routes;
        _pendingRouteConfirmation = selectedRoute;
        _pendingRoute = int.tryParse(normalizeRouteLabel(selectedRoute));
        _status = 'Confirm Bus $selectedRoute for $_pendingDestination.';
      });
      await _speak(
        'Found 3 possible bus routes for $_pendingDestination: Bus '
        '${routes[0]}, Bus ${routes[1]}, and Bus ${routes[2]}. Would you like '
        'to confirm Bus $selectedRoute? Say Yes to confirm, or say Map to get '
        'walking directions.',
      );
      await _startNavigationInput(speakPrompt: false);
    } on _GeminiApiException catch (error) {
      if (generation != _sessionGeneration) return;
      if (mounted) setState(() => _isThinking = false);
      await _reportError(
        'Gemini could not suggest routes (HTTP ${error.statusCode})'
        '${error.detail.isEmpty ? '.' : ': ${error.detail}'}',
      );
    } on TimeoutException {
      if (generation != _sessionGeneration) return;
      if (mounted) setState(() => _isThinking = false);
      await _reportError('Gemini did not respond in time. Please try again.');
    } on SocketException catch (error) {
      if (generation != _sessionGeneration) return;
      if (mounted) setState(() => _isThinking = false);
      await _reportError('Could not connect to Gemini: ${error.message}');
    } on http.ClientException catch (error) {
      if (generation != _sessionGeneration) return;
      if (mounted) setState(() => _isThinking = false);
      await _reportError('Could not reach Gemini: ${error.message}');
    } on FormatException catch (error) {
      if (generation != _sessionGeneration) return;
      if (mounted) setState(() => _isThinking = false);
      await _reportError('Gemini returned invalid route suggestions: $error');
    } catch (error) {
      if (generation != _sessionGeneration) return;
      if (mounted) setState(() => _isThinking = false);
      await _reportError('Could not prepare route suggestions: $error');
    }
  }

  Future<void> _askStopConfirmation(_BusStop stop) async {
    _confirmationNoMatchRetries = 0;
    await _speak(
      'I heard ${stop.name}. Is that correct? Please say yes or no.',
    );
    if (!mounted || _pendingStop?.id != stop.id) return;
    await _listenForStopConfirmation();
  }

  Future<void> _askRouteTravelConfirmation(String route) async {
    _pendingRouteConfirmation = route;
    if (mounted) {
      setState(() {
        _isListening = false;
        _status = 'Confirm travel on route $route.';
      });
    }
    await _speak(
      'Would you like to travel on bus route $route? '
      'Say yes to start tracking this bus, or no to choose another route.',
    );
  }

  Future<void> _listenForStopConfirmation() async {
    try {
      final available = await _ensureSpeechInitialized();
      if (!available) {
        await _reportError(
          'Speech recognition is unavailable. Tap once and say yes or no.',
        );
        return;
      }
      if (!mounted) return;
      setState(() {
        _isListening = true;
        _status = 'Is ${_pendingStop!.name} correct? Say yes or no.';
      });
      _listeningAnimationController.repeat(reverse: true);
      var finalResultHandled = false;
      await _speech.listen(
        listenOptions: SpeechListenOptions(
          listenFor: voiceListenDuration,
          pauseFor: voiceSilenceDuration,
          localeId: _useTelugu ? 'te_IN' : 'en_IN',
          listenMode: ListenMode.dictation,
          partialResults: true,
          contextualPhrases: const <String>['yes', 'no', 'correct'],
        ),
        onResult: (result) {
          if (!mounted || _confirmationHandled) return;
          final transcript = result.recognizedWords.trim();
          if (result.finalResult) {
            if (finalResultHandled) return;
            finalResultHandled = true;
            unawaited(
              _stopListeningBefore(() => _handleStopConfirmation(transcript)),
            );
          } else if (transcript.isNotEmpty) {
            setState(() => _status = 'I heard: $transcript');
          }
        },
      );
    } catch (error) {
      if (mounted) setState(() => _isListening = false);
      _stopListeningAnimation();
      if (_pendingStop != null && !_confirmationHandled) {
        await _reportError(
          'I could not start yes-or-no listening. Tap once and say yes or no. '
          'Details: $error',
        );
      }
    }
  }

  Future<void> _handleConfirmationSpeechError(String error) async {
    if (!mounted || _pendingStop == null || _confirmationHandled) return;
    _stopListeningAnimation();
    setState(() => _isListening = false);
    await _speech.stop();
    if (_isNoMatchSpeechError(error) && _confirmationNoMatchRetries < 1) {
      _confirmationNoMatchRetries++;
      _updateStatus('I did not catch that. Listening again for yes or no.');
      await _speak('I did not catch that. Please say yes or no again.');
      if (mounted && _pendingStop != null && !_confirmationHandled) {
        await _listenForStopConfirmation();
      }
      return;
    }
    if (_isNoMatchSpeechError(error)) {
      await _reportError(
        'I still could not hear a yes or no. Tap once to try the confirmation again.',
      );
      return;
    }
    await _reportError(_speechErrorMessage(error));
  }

  Future<void> _stopListeningBefore(
    Future<void> Function() processResult,
  ) async {
    try {
      await _speech.stop();
    } catch (error) {
      if (mounted) {
        await _reportError('Could not stop speech recognition: $error');
      }
      return;
    }
    if (!mounted) return;
    setState(() => _isListening = false);
    _stopListeningAnimation();
    await processResult();
  }

  Future<void> _handleStopConfirmation(String transcript) async {
    if (_pendingStop == null || _confirmationHandled) return;
    final answer = parseConfirmationAnswer(transcript);
    if (answer != ConfirmationAnswer.unrecognized) {
      await _handleNavigationSpeech(transcript);
      return;
    }
    if (_isNoMatchSpeechError(transcript) || transcript.trim().isEmpty) {
      if (mounted) setState(() => _isListening = false);
      await _reportError('I did not catch that. Please say yes or no.');
      if (_pendingStop != null && !_confirmationHandled) {
        await _listenForStopConfirmation();
      }
      return;
    }
    if (mounted) {
      setState(() {
        _isListening = false;
        _status = 'I heard: $transcript\nPlease say yes or no.';
      });
    }
    await _askStopConfirmation(_pendingStop!);
  }

  bool _isNoMatchSpeechError(String error) =>
      error.toLowerCase().contains('no_match') ||
      error.toLowerCase().contains('nomatch') ||
      error.toLowerCase().contains('no match');

  _BusStop? _matchBusStop(String spokenPhrase) {
    final query = _normalize(spokenPhrase);
    final exactMatches =
        _busStops
            .where((stop) => query.contains(_normalize(stop.name)))
            .toList()
          ..sort((a, b) => b.name.length.compareTo(a.name.length));
    if (exactMatches.isNotEmpty) return exactMatches.first;

    final queryTokens = query
        .split(' ')
        .where((token) => token.length > 2 && !_stopWords.contains(token))
        .toSet();
    if (queryTokens.isEmpty) return null;

    _BusStop? best;
    var bestScore = 0.0;
    for (final stop in _busStops) {
      final nameTokens = _normalize(stop.name)
          .split(' ')
          .where((token) => token.length > 2)
          .toSet();
      if (nameTokens.isEmpty) continue;
      final matchedTokens = queryTokens.intersection(nameTokens).length;
      final score = matchedTokens / nameTokens.length;
      if (score > bestScore) {
        best = stop;
        bestScore = score;
      }
    }
    return bestScore >= 0.75 ? best : null;
  }

  String _normalize(String value) => value
      .toLowerCase()
      .replaceAll(RegExp(r'[^a-z0-9\u0C00-\u0C7F]+'), ' ')
      .trim()
      .replaceAll(RegExp(r'\s+'), ' ');

  String _speechErrorMessage(String error) {
    final normalized = error.toLowerCase();
    if (normalized.contains('network') ||
        normalized.contains('server_disconnected')) {
      return 'Voice recognition could not connect. Check Wi-Fi or mobile data, '
          'then tap to try again.';
    }
    if (normalized.contains('permission')) {
      return 'Microphone access is blocked. Allow it in app settings, then '
          'tap to try again.';
    }
    if (normalized.contains('language')) {
      return 'English voice recognition is unavailable on this device. Check '
          'the installed speech recognition languages.';
    }
    if (normalized.contains('busy')) {
      return 'Voice recognition is busy. Wait a moment, then tap to try again.';
    }
    if (normalized.contains('audio')) {
      return 'The microphone could not be accessed. Check that no other app '
          'is using it, then try again.';
    }
    return 'Voice recognition is unavailable. Check microphone and speech '
        'recognition settings, then tap to try again.';
  }

  static const Set<String> _stopWords = <String>{
    'the',
    'bus',
    'stop',
    'please',
    'take',
    'me',
    'to',
    'go',
    'destination',
    'near',
    'at',
    'i',
    'im',
    'am',
    'want',
    'how',
    'use',
    'help',
  };

  Future<void> _vibrateForStopSelection() async {
    await _vibrate(110, 255);
    await Future<void>.delayed(const Duration(milliseconds: 140));
    await _vibrate(110, 255);
  }

  void _stopListeningAnimation() {
    _listeningAnimationController
      ..stop()
      ..value = 0;
  }

  Future<void> _beginWalkingGuidance(_BusStop stop) async {
    setState(() {
      _navigationStarted = true;
      _hasArrivedAtStop = false;
      _hasAnnouncedInitialDirection = false;
      _nextDistanceMilestone = 50;
    });
    try {
      if (!await _requestLocationPermission()) {
        if (mounted) setState(() => _navigationStarted = false);
        await _reportError(
          'Turn on location and allow access to start GPS directions.',
        );
        return;
      }
      await _speak(
        'Starting GPS walking guidance from your current location to '
        '${stop.name}. I will announce compass direction and straight-line '
        'distance.',
      );
      final position = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.high,
          timeLimit: Duration(seconds: 15),
        ),
      );
      _startLocationMonitoring();
      _handleLocationUpdate(position, announceInitialDirection: true);
    } on TimeoutException {
      if (mounted) setState(() => _navigationStarted = false);
      await _reportError(
        'GPS did not respond. Move outdoors and say map to try again.',
      );
    } catch (error) {
      if (mounted) setState(() => _navigationStarted = false);
      await _reportError('Could not start GPS directions: $error');
    }
  }

  Future<String> _generateGeminiContent({
    required String systemPrompt,
    required String userPrompt,
    required Duration timeout,
    bool jsonResponse = false,
  }) async {
    final generationConfig = <String, Object>{'temperature': 0.2};
    if (jsonResponse) {
      generationConfig['responseMimeType'] = 'application/json';
    }
    final response = await http
        .post(
          Uri.parse(_apiEndpoint),
          headers: <String, String>{
            'x-goog-api-key': _geminiApiKey.trim(),
            'Content-Type': 'application/json',
          },
          body: jsonEncode(<String, Object>{
            'systemInstruction': <String, Object>{
              'parts': <Map<String, String>>[
                <String, String>{'text': systemPrompt},
              ],
            },
            'contents': <Map<String, Object>>[
              <String, Object>{
                'role': 'user',
                'parts': <Map<String, String>>[
                  <String, String>{'text': userPrompt},
                ],
              },
            ],
            'generationConfig': generationConfig,
          }),
        )
        .timeout(timeout);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw _GeminiApiException(
        response.statusCode,
        _geminiErrorDetail(response.body),
      );
    }

    final decoded = jsonDecode(response.body);
    if (decoded is! Map<String, dynamic> ||
        decoded['candidates'] is! List ||
        (decoded['candidates'] as List).isEmpty ||
        (decoded['candidates'] as List).first is! Map<String, dynamic>) {
      throw const FormatException('Gemini returned an unexpected response.');
    }
    final candidate =
        (decoded['candidates'] as List).first as Map<String, dynamic>;
    final content = candidate['content'];
    final parts = content is Map<String, dynamic> ? content['parts'] : null;
    final text = parts is List && parts.isNotEmpty && parts.first is Map
        ? (parts.first as Map)['text']
        : null;
    if (text is! String || text.trim().isEmpty) {
      throw const FormatException('Gemini returned an empty response.');
    }
    return text.trim();
  }

  Future<bool> _requestLocationPermission() async {
    if (!await Geolocator.isLocationServiceEnabled()) {
      _updateStatus(
        'Device location is off. Turn it on to start voice directions and '
        'detect arrival at the bus stop.',
      );
      return false;
    }
    var permission = await Geolocator.checkPermission();
    if (permission == LocationPermission.denied) {
      permission = await Geolocator.requestPermission();
    }
    if (permission == LocationPermission.denied ||
        permission == LocationPermission.deniedForever) {
      _updateStatus(
        'Location permission is needed for voice directions and the 20-meter '
        'arrival check.',
      );
      return false;
    }
    return true;
  }

  void _startLocationMonitoring() {
    if (_positionSubscription != null) return;
    _positionSubscription =
        Geolocator.getPositionStream(
          locationSettings: const LocationSettings(
            accuracy: LocationAccuracy.high,
            distanceFilter: 3,
          ),
        ).listen(
          _handleLocationUpdate,
          onError: (Object error) {
            _updateStatus('Location tracking stopped: $error');
          },
        );
  }

  void _handleLocationUpdate(
    Position position, {
    bool announceInitialDirection = false,
  }) {
    final stop = _targetStop;
    final monitoringRideDestination =
        _busArrivalAnnounced && !_getOffAlertAnnounced;
    if (stop == null ||
        (!_navigationStarted && !monitoringRideDestination) ||
        (_hasArrivedAtStop && !monitoringRideDestination)) {
      return;
    }
    if (position.accuracy > maximumRideLocationAccuracyMeters) {
      if (!_navigationStarted) return;
      final message =
          'GPS accuracy is ${position.accuracy.round()} meters. Move to an '
          'open area and tap once to retry for a better location fix.';
      _updateStatus(message);
      if (announceInitialDirection) unawaited(_speak(message));
      return;
    }
    final distance = Geolocator.distanceBetween(
      position.latitude,
      position.longitude,
      stop.latitude,
      stop.longitude,
    );
    final bearing = Geolocator.bearingBetween(
      position.latitude,
      position.longitude,
      stop.latitude,
      stop.longitude,
    );
    if (monitoringRideDestination &&
        shouldAnnounceGetOff(
          distanceMeters: distance,
          accuracyMeters: position.accuracy,
        )) {
      _getOffAlertAnnounced = true;
      _updateStatus('Approaching ${stop.name}. Get ready to get off.');
      unawaited(_vibrate(500, 255));
      unawaited(
        _speak(
          'Your destination, ${stop.name}, is about 300 meters away. '
          'Please get ready to get off the bus.',
        ),
      );
    }
    if (!_navigationStarted || _hasArrivedAtStop) return;
    if (distance <= 20 && position.accuracy <= 20) {
      unawaited(_announceBusStopArrival());
    } else if (distance <= 20) {
      if (_nextDistanceMilestone > 15) _nextDistanceMilestone = 15;
      _updateStatus(
        '${stop.name}\nNear the stop; waiting for a more accurate GPS fix.',
      );
      if (_nextDistanceMilestone == 15) {
        _nextDistanceMilestone = 0;
        unawaited(_vibrate(100, 180));
        unawaited(
          _speak(
            'You are very close to ${stop.name}. Waiting for a more accurate '
            'GPS fix before confirming arrival.',
          ),
        );
      }
    } else if (announceInitialDirection && !_hasAnnouncedInitialDirection) {
      _hasAnnouncedInitialDirection = true;
      final direction = _cardinalDirection(bearing);
      _nextDistanceMilestone = distance > 50
          ? 50
          : distance > 15
          ? 25
          : 15;
      final message =
          'Start walking generally $direction toward ${stop.name}. '
          'The stop is about ${distance.round()} meters away in a straight '
          'line. Stay on a safe, accessible footpath and use caution at '
          'crossings. GPS gives the direction and distance, not sidewalk '
          'turn-by-turn instructions.';
      _updateStatus(
        '${stop.name}\n${distance.round()} m away\nHead $direction\n'
        'Straight-line GPS guidance',
      );
      unawaited(_speak(message));
    } else if (distance <= _nextDistanceMilestone) {
      final milestone = _nextDistanceMilestone;
      _nextDistanceMilestone = milestone == 50 ? 25 : 15;
      final direction = _cardinalDirection(bearing);
      _updateStatus('${stop.name}\nAbout $milestone m away\nHead $direction');
      unawaited(_vibrate(100, 210));
      unawaited(
        _speak(
          'Continue generally $direction toward ${stop.name}. The bus stop is '
          'about $milestone meters away in a straight line. Stay on a safe '
          'accessible path.',
        ),
      );
    }
  }

  String _cardinalDirection(double bearing) {
    const directions = <String>[
      'north',
      'northeast',
      'east',
      'southeast',
      'south',
      'southwest',
      'west',
      'northwest',
    ];
    final index = ((bearing + 22.5) / 45).floor() % directions.length;
    return directions[index];
  }

  Future<void> _checkStopProximity() async {
    if (_hasArrivedAtStop || _targetStop == null || !_navigationStarted) return;
    try {
      if (!await _requestLocationPermission()) return;
      final position = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.high,
          timeLimit: Duration(seconds: 15),
        ),
      );
      if (_positionSubscription == null) _startLocationMonitoring();
      _handleLocationUpdate(position, announceInitialDirection: true);
    } catch (error) {
      await _reportError(
        'Could not get your GPS location. Check that location is turned on '
        'and try again. Details: $error',
      );
    }
  }

  Future<void> _announceBusStopArrival() async {
    if (_hasArrivedAtStop) return;
    final stopName = _targetStop!.name;
    final route = _targetRoute;
    setState(() {
      _hasArrivedAtStop = true;
      _status = route == null
          ? 'Arrived at $stopName.'
          : 'Arrived at $stopName. Waiting for your bus.';
    });
    await _positionSubscription?.cancel();
    _positionSubscription = null;
    await _vibrate(220, 255);
    await Future<void>.delayed(const Duration(milliseconds: 160));
    await _vibrate(220, 255);
    if (route == null) {
      await _speak('You have arrived at $stopName.');
      return;
    }
    await _speak(
      'You have arrived at $stopName. I will alert you when your bus arrives.',
    );
    if (!_isScanning) await _startBeaconScan();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_checkStopProximity());
    }
  }

  Future<void> _selectBeaconRoute(
    String route, {
    bool announce = true,
    int? routeId,
  }) async {
    await _stopBeaconScan();
    if (!mounted) return;
    final numericRoute = routeId ?? int.tryParse(normalizeRouteLabel(route));
    _targetBeaconIsNear = false;
    setState(() {
      _targetRoute = route;
      _busArrivalAnnounced = false;
      _getOffAlertAnnounced = false;
      _targetRouteId = numericRoute != null && numericRoute <= 255
          ? numericRoute
          : null;
      _status = 'Waiting for your bus.';
    });
    if (announce) {
      await _speak(
        'Bus route $route selected. I will let you know when it arrives.',
      );
    }
    await _startBeaconScan();
  }

  Future<void> _startBeaconScan() async {
    if (_isScanning) return;

    final permissions = await <Permission>[
      Permission.bluetoothScan,
      Permission.bluetoothConnect,
      Permission.locationWhenInUse,
    ].request();
    final denied = permissions.entries
        .where((entry) => !entry.value.isGranted)
        .map((entry) => entry.key)
        .toList();
    if (denied.isNotEmpty) {
      await _reportError(
        'Bluetooth and location permissions are needed to detect your '
        'selected bus nearby. Enable them in device settings and try again.',
      );
      return;
    }

    setState(() {
      _isScanning = true;
      _status = 'Waiting for your bus.';
    });
    try {
      _scanSubscription = _ble
          .scanForDevices(
            withServices: const <Uuid>[],
            scanMode: ScanMode.lowLatency,
          )
          .listen(
            _handleDiscoveredDevice,
            onError: (Object error) {
              unawaited(_stopBeaconScan());
              unawaited(_reportError('Nearby bus detection failed: $error'));
            },
          );
    } catch (error) {
      await _stopBeaconScan();
      await _reportError('Could not start nearby bus detection: $error');
    }
  }

  void _handleDiscoveredDevice(DiscoveredDevice device) {
    final targetRoute = _targetRoute;
    final targetRouteId = _targetRouteId;
    if (device.rssi < -100 || targetRoute == null) return;
    final packet = TransitBeaconPacket.tryParse(device.manufacturerData);
    final matchesName = isTargetBusBeacon(device.name, targetRoute);
    final matchesPacket =
        targetRouteId != null && packet?.routeId == targetRouteId;
    if (!matchesName && !matchesPacket) return;

    final event = updateBusBeaconProximity(
      isNear: _targetBeaconIsNear,
      rssi: device.rssi,
    );
    if (event == BusBeaconEvent.arrived) {
      _targetBeaconIsNear = true;
      _busArrivalAnnounced = true;
      if (mounted) {
        setState(() => _status = 'Your bus is here. Board now.');
      }
      unawaited(_speak('Your bus is here. Board now.'));
      unawaited(_playBusArrivalFeedback());
      unawaited(_startRideDestinationMonitoring());
    } else if (event == BusBeaconEvent.departed) {
      _targetBeaconIsNear = false;
      if (mounted) {
        setState(() => _status = 'Waiting for your bus.');
      }
    } else if (_targetBeaconIsNear && mounted) {
      setState(() => _status = 'Your bus is here.');
    }
  }

  Future<void> _playBusArrivalFeedback() async {
    await _vibrate(500, 255);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    await _vibrate(500, 255);
  }

  Future<void> _startRideDestinationMonitoring() async {
    final stop = _targetStop;
    if (stop == null) {
      _updateStatus(
        'Bus detected. Select a destination to get an arrival alert.',
      );
      return;
    }
    if (!await _requestLocationPermission()) {
      await _reportError(
        'The bus was detected, but location access is needed to alert you '
        'when ${stop.name} is 300 meters away.',
      );
      return;
    }
    _startLocationMonitoring();
    try {
      final position = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.high,
          timeLimit: Duration(seconds: 15),
        ),
      );
      _handleLocationUpdate(position);
    } catch (error) {
      _updateStatus(
        'Bus detected. Waiting for GPS to alert you near ${stop.name}. '
        'The current location request failed: $error',
      );
    }
  }

  Future<void> _vibrate(int duration, int amplitude) async {
    try {
      await Vibration.vibrate(duration: duration, amplitude: amplitude);
    } catch (error) {
      try {
        await Vibration.vibrate(duration: duration);
        _updateStatus('Using basic vibration feedback.');
      } catch (fallbackError) {
        await HapticFeedback.vibrate();
        _updateStatus(
          'The vibration plugin failed ($error; $fallbackError); using the '
          'device haptic fallback.',
        );
      }
    }
  }

  Future<void> _onLongPress() async {
    _sessionGeneration++;
    if (_isListening) await _speech.stop();
    _stopListeningAnimation();
    await _positionSubscription?.cancel();
    _positionSubscription = null;
    await _stopBeaconScan();
    setState(() {
      _targetStop = null;
      _pendingStop = null;
      _pendingDestination = null;
      _pendingRoute = null;
      _pendingRouteOptions = <String>[];
      _targetRoute = null;
      _pendingRouteConfirmation = null;
      _targetRouteId = null;
      _navigationStarted = false;
      _hasArrivedAtStop = false;
      _hasAnnouncedInitialDirection = false;
      _targetBeaconIsNear = false;
      _busArrivalAnnounced = false;
      _getOffAlertAnnounced = false;
      _confirmationHandled = false;
      _confirmationNoMatchRetries = 0;
      _nextDistanceMilestone = 50;
      _isListening = false;
      _isThinking = false;
      _aiMode = false;
      _status = 'Metro Pulse ready.';
    });
    await _vibrate(180, 255);
    await _speak('Route reset. Metro Pulse ready.');
  }

  Future<void> _stopBeaconScan() async {
    await _scanSubscription?.cancel();
    _scanSubscription = null;
    if (mounted) setState(() => _isScanning = false);
  }

  Future<void> _askAssistant() async {
    if (_isThinking || _isListening) return;

    final permission = await Permission.microphone.request();
    if (!permission.isGranted) {
      await _reportError(
        'Microphone permission is required to ask a transit question.',
      );
      return;
    }

    try {
      final available = await _ensureSpeechInitialized();
      if (!available) {
        await _reportError(
          'Speech recognition is not available on this device.',
        );
        return;
      }
      setState(() {
        _isListening = true;
        _status = 'Listening for your transit question.';
      });
      _listeningAnimationController.repeat(reverse: true);
      await _speak('What would you like to know about your trip?');
      var finalResultHandled = false;
      await _speech.listen(
        listenOptions: SpeechListenOptions(
          listenFor: voiceListenDuration,
          pauseFor: voiceSilenceDuration,
          localeId: _useTelugu ? 'te_IN' : 'en_IN',
          listenMode: ListenMode.dictation,
          partialResults: true,
        ),
        onResult: (result) {
          if (!mounted) return;
          final transcript = result.recognizedWords.trim();
          if (result.finalResult) {
            if (finalResultHandled) return;
            finalResultHandled = true;
            unawaited(
              _stopListeningBefore(() => _sendTransitQuery(transcript)),
            );
          } else if (transcript.isNotEmpty) {
            setState(() => _status = 'I heard: $transcript');
          }
        },
      );
    } catch (error) {
      if (mounted) setState(() => _isListening = false);
      _stopListeningAnimation();
      await _reportError('Could not start the assistant: $error');
    }
  }

  Future<void> _sendTransitQuery(String query) async {
    final generation = _sessionGeneration;
    final trimmedQuery = query.trim();
    if (trimmedQuery.isEmpty) {
      if (mounted) setState(() => _isListening = false);
      await _reportError(
        'I did not catch that. Tap once and ask your question again.',
      );
      return;
    }

    if (_geminiApiKey.trim().isEmpty) {
      if (mounted) setState(() => _isListening = false);
      _stopListeningAnimation();
      await _reportError(
        'Gemini is not configured. Add a Gemini API key to use AI assistance.',
      );
      return;
    }

    setState(() {
      _isListening = false;
      _isThinking = true;
      _status = 'Finding an answer to: $trimmedQuery';
    });
    _stopListeningAnimation();
    try {
      final answer = await _generateGeminiContent(
        systemPrompt:
            'You are Metro Pulse, an accessible conversational transit '
            'assistant. Be concise, clear, and safety-conscious. Do not claim '
            'live schedule, vehicle, or location information unless verified '
            'from context. Identify uncertain route suggestions as unverified.'
            '${_useTelugu ? ' Respond naturally in Telugu using Telugu script.' : ''}',
        userPrompt: trimmedQuery,
        timeout: const Duration(seconds: 30),
      );
      if (!mounted || generation != _sessionGeneration) return;
      setState(() {
        _status = answer;
        _isThinking = false;
      });
      await _speak(answer);
    } on _GeminiApiException catch (error) {
      if (generation != _sessionGeneration) return;
      if (mounted) setState(() => _isThinking = false);
      final message = switch (error.statusCode) {
        401 || 403 =>
          'Gemini rejected the API key. Check that the key is valid and the app '
              'was rebuilt with it.',
        429 => 'Gemini rate limit reached. Please try again later.',
        _ =>
          'Gemini returned HTTP ${error.statusCode}'
              '${error.detail.isEmpty ? '.' : ': ${error.detail}'}',
      };
      await _reportError(message);
    } on TimeoutException {
      if (generation != _sessionGeneration) return;
      if (mounted) setState(() => _isThinking = false);
      await _reportError(
        'Gemini did not respond within 30 seconds. Check your internet connection and try again.',
      );
    } on SocketException catch (error) {
      if (generation != _sessionGeneration) return;
      if (mounted) setState(() => _isThinking = false);
      await _reportError(
        'The phone could not connect to Gemini. Check Wi-Fi or mobile data. ${error.message}',
      );
    } on http.ClientException catch (error) {
      if (generation != _sessionGeneration) return;
      if (mounted) setState(() => _isThinking = false);
      await _reportError(
        'The phone could not reach Gemini. Check Wi-Fi or mobile data. ${error.message}',
      );
    } on FormatException catch (error) {
      if (generation != _sessionGeneration) return;
      if (mounted) setState(() => _isThinking = false);
      await _reportError('Gemini returned an unreadable response: $error');
    } catch (error) {
      if (generation != _sessionGeneration) return;
      if (mounted) setState(() => _isThinking = false);
      await _reportError('The AI request failed: $error');
    }
  }

  String _geminiErrorDetail(String body) {
    try {
      final decoded = jsonDecode(body);
      if (decoded is Map<String, dynamic>) {
        final error = decoded['error'];
        if (error is Map<String, dynamic> && error['message'] is String) {
          return (error['message'] as String).trim();
        }
      }
    } on FormatException {
      return '';
    }
    return '';
  }

  Future<void> _speak(String text) async {
    final spokenText = _useTelugu
        ? teluguSpeechText(
            text,
          ).replaceAll(RegExp('charminar', caseSensitive: false), 'చార్మినార్')
        : text;
    final queuedSpeech = _speechQueue.then((_) async {
      try {
        await _tts.speak(spokenText);
      } catch (error) {
        _updateStatus('Speech output failed: $error');
      }
    });
    _speechQueue = queuedSpeech;
    await queuedSpeech;
  }

  Future<void> _reportError(String message) async {
    _updateStatus(message);
    await _speak(message);
  }

  void _updateStatus(String message) {
    if (mounted) setState(() => _status = message);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _scanSubscription?.cancel();
    _positionSubscription?.cancel();
    _speech.stop();
    _tts.stop();
    _listeningAnimationController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final icon = _isListening
        ? Icons.mic
        : _isThinking
        ? Icons.auto_awesome
        : _aiMode
        ? Icons.graphic_eq
        : _isScanning
        ? Icons.bluetooth_searching
        : _navigationStarted
        ? Icons.navigation
        : Icons.directions_bus;
    final semanticState = _isListening
        ? 'Listening'
        : _isThinking
        ? 'Thinking'
        : _isScanning
        ? 'Waiting for your bus'
        : _navigationStarted
        ? _status
        : 'Ready';

    return Scaffold(
      backgroundColor: _background,
      body: SafeArea(
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: _onSingleTap,
          onDoubleTap: _onDoubleTap,
          onLongPress: _onLongPress,
          child: Semantics(
            container: true,
            onTap: _onSingleTap,
            customSemanticsActions: <CustomSemanticsAction, VoidCallback>{
              const CustomSemanticsAction(label: 'Get assistance'):
                  _onDoubleTap,
              const CustomSemanticsAction(label: 'Cancel or reset navigation'):
                  _onLongPress,
            },
            label: 'Metro Pulse. $semanticState.',
            hint:
                'Single tap to speak a destination. Double tap for AI assistance. '
                'Long press to cancel or reset navigation.',
            child: SizedBox.expand(
              child: Center(
                child: AnimatedBuilder(
                  animation: _listeningAnimationController,
                  builder: (context, child) {
                    final pulse = _isListening
                        ? 0.92 + _listeningAnimationController.value * 0.12
                        : 1.0;
                    return Transform.scale(scale: pulse, child: child);
                  },
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        const Text(
                          'METRO PULSE',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            color: _accent,
                            fontSize: 32,
                            fontWeight: FontWeight.w900,
                            letterSpacing: 2,
                          ),
                        ),
                        const SizedBox(height: 12),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: <Widget>[
                            TextButton(
                              onPressed: () => _setVoiceLanguage(false),
                              child: Text(
                                _useTelugu ? 'English' : 'English ✓',
                                style: const TextStyle(
                                  color: _accent,
                                  fontSize: 18,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                            const SizedBox(width: 12),
                            TextButton(
                              onPressed: () => _setVoiceLanguage(true),
                              child: Text(
                                _useTelugu ? 'తెలుగు ✓' : 'తెలుగు',
                                style: const TextStyle(
                                  color: _accent,
                                  fontSize: 18,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 32),
                        Container(
                          width: 232,
                          height: 232,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            border: Border.all(color: _accent, width: 3),
                            boxShadow: <BoxShadow>[
                              BoxShadow(
                                color: _accent.withValues(
                                  alpha: _isListening ? 0.48 : 0.18,
                                ),
                                blurRadius: _isListening ? 42 : 24,
                                spreadRadius: _isListening ? 8 : 2,
                              ),
                            ],
                          ),
                          child: Icon(
                            icon,
                            size: 112,
                            color: _accent,
                            semanticLabel: 'Metro Pulse navigation state',
                          ),
                        ),
                        const SizedBox(height: 28),
                        Text(
                          _status,
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 24,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _BusStop {
  const _BusStop({
    required this.id,
    required this.name,
    required this.latitude,
    required this.longitude,
  });

  final String id;
  final String name;
  final double latitude;
  final double longitude;
}
