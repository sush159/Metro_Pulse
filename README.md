# Metro Pulse

Voice-first Hyderabad transit assistance for Android and Flutter, with
high-contrast, touch-and-voice controls.

## Voice controls and navigation

- On launch, Metro Pulse announces its voice controls. Single tap listens for
  a destination, double tap switches to the Gemini conversational assistant, and
  long press resets the route and stops scanning. Use the English/తెలుగు
  buttons to switch spoken prompts and speech recognition language. English is
  selected by default. Telugu requires a Telugu text-to-speech voice and speech
  recognition language installed on the Android device.
- Route, confirmation, GPS, bus-arrival, and get-off announcements are spoken in
  the selected language. Gemini assistant replies follow the selected language.
  Some stop names may still be pronounced as written in the transit dataset.
- Saying “Charminar” offers the demo routes 23C, 9M, and 65, then asks whether
  to confirm 23C or request a map. Confirming starts nearby BLE scanning for
  the selected route. Other spoken destinations use Gemini to suggest three
  plausible routes; these suggestions are not verified service assignments.
- The bundled stop and TGSRTC GTFS dataset remains available for stop matching
  and walking guidance. Route data is scheduled service data, not a live bus
  feed or a recommendation based on the rider's origin.
- Navigation uses the phone's GPS location to calculate bearing and
  straight-line distance to a matched stop. Spoken updates are paced at
  distance milestones.
- GPS progress is bearing and straight-line distance to a stop, not
  sidewalk-level turn-by-turn routing. It cannot identify safe crossings,
  footpaths, or obstacles; follow accessible paths and use independent
  judgment.
- Say “Map” at the route confirmation prompt to start GPS walking guidance
  when the destination matches a bundled stop. GPS provides bearing and
  straight-line distance, not sidewalk-level turn-by-turn routing.
- Confirming a route starts a continuous `flutter_reactive_ble` scan. Keep
  Metro Pulse running for detection; Android may pause scanning if the app is
  backgrounded or terminated because this build does not include a dedicated
  Android foreground service.
- The selected route alerts once when its BLE signal reaches -65 dBm or
  stronger, and rearms after dropping to -80 dBm or weaker. Signal strength
  varies by device and surroundings.
- Each speech question listens for up to six seconds. After the selected bus
  is detected, GPS monitors the selected destination and speaks/vibrates an
  alert when it is about 300 meters away. Keep location enabled and Metro Pulse
  running during the ride.

The route lookup is generated from the **TGSRTC Buses GTFS** ZIP resource on
the [OpenCity Hyderabad Bus Stops dataset](https://data.opencity.in/dataset/hyderabad-bus-stops)
(feed dated 8 February 2026). It joins GTFS `stop_times.txt`, `trips.txt`, and
`routes.txt` by stop and trip IDs. These are published scheduled route
assignments, not live service or a computed best route for a rider's origin.
When a stop has many services, Metro Pulse speaks at most three route numbers.
A nearby bus is matched by the BLE local name `Bus_<route>` (for example,
`Bus_23C`); the app also supports this optional manufacturer telemetry packet:

| Bytes | Meaning |
| --- | --- |
| 0–1 | Manufacturer/company ID `0xFFAA`, little-endian (`AA FF`) |
| 2 | Target route ID |
| 3 | Door (`01` front, `02` rear) |
| 4 | Next stop ID |
| 5 | ETA in minutes |

The selected route triggers one English spoken arrival alert and a two-pulse
haptic pattern at -65 dBm or stronger; it rearms at -80 dBm or weaker. RSSI is
an approximate proximity signal, not a reliable distance measurement. The
Arduino/DFPlayer public announcement node is separate hardware.

### Test with a friend's Android phone

1. On the transmitting phone, install a BLE advertiser app such as Nordic
   **nRF Connect**. Its advertiser feature requires Android hardware that
   supports Bluetooth LE advertising.
2. Create a legacy BLE advertisement and set its local name to exactly
   `Bus_<route>` for the selected route (for example, `Bus_23C`). No
   service UUID or manufacturer data is required for name-based matching.
   Start advertising and keep the advertiser app open while testing. Some
   phones stop advertising when the app is backgrounded or battery-restricted.
3. On the receiving phone, turn on Bluetooth and Location, open Metro Pulse,
   allow microphone access for voice input, and allow Bluetooth/Nearby Devices
   and Location when prompted. Say “Charminar” and confirm Bus 23C.
4. Bring the phones close together. Metro Pulse filters for the selected route
   and gives its arrival alert when the signal reaches the configured
   threshold. Signal strength varies by device and surroundings.

An iPhone generally cannot advertise an arbitrary BLE local name through a
standard user-facing setting, so use a compatible Android phone or a dedicated
BLE advertiser if the friend's phone is an iPhone.

## Run on an Android phone

Create a Gemini API key in [Google AI Studio](https://aistudio.google.com/app/apikey).
From the project directory, create a file named `local_secrets.json` with this
content, replacing the sample value with your Gemini key:

```json
{
  "GEMINI_API_KEY": "paste-your-key-between-these-quotes"
}
```

This file is listed in `.gitignore`, so it will not be included in normal Git
commits. Connect the phone with USB debugging enabled and run either command
from the project directory in PowerShell:

```powershell
flutter run --dart-define-from-file=local_secrets.json
```

To create an APK instead:

```powershell
flutter build apk --debug --dart-define-from-file=local_secrets.json
```

Without a key, the Charminar route flow, local stop matching, GPS cues, and BLE
handling remain available; Gemini assistance and other-destination route
suggestions require the key. Do not share `local_secrets.json` or the resulting
APK. Build-time keys can still be extracted from a distributed APK, so this
method is suitable for local development/testing, not for protecting a key in a
public release. Do not paste the key into chat or Dart source code.

## Hyderabad bus-stop data

`assets/data/hyderabad_bus_stops.csv` is the “Hyderabad Bus Stops” CSV hosted by
[OpenCity](https://data.opencity.in/dataset/88e2d145-7ec6-4666-88dd-6cf18b18312e).
The dataset record attributes the CSV to TSRTC original data and labels the
dataset “Other (Public Domain)”; confirm the source terms before redistributing
the data or app. The feed contains 5,028 stop records.
`assets/data/hyderabad_stop_routes.json` is the compact stop-to-route index
generated from the GTFS route and stop-time resources in the same dataset.

The Android manifest already declares fine and coarse location permissions.
The app requests location access at runtime for voice guidance and proximity
detection. Gemini errors report connection failures, invalid keys, rate limits,
and rejected model requests.
