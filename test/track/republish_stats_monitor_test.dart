// Copyright 2026 LiveKit, Inc.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import 'package:flutter/services.dart';

import 'package:flutter_test/flutter_test.dart';

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/stats/stats.dart';
import 'package:livekit_client/src/support/native.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const webrtcChannel = MethodChannel('FlutterWebRTC.Method');

  setUp(() {
    messenger.setMockMethodCallHandler(webrtcChannel, (call) async {
      if (call.method == 'getUserMedia') {
        return <String, dynamic>{
          'streamId': 'stream-1',
          'audioTracks': [
            <String, dynamic>{'id': 'mic-1', 'label': 'mic', 'kind': 'audio', 'enabled': true},
          ],
          'videoTracks': <dynamic>[],
        };
      }
      return null;
    });
    messenger.setMockMethodCallHandler(Native.channel, (call) async => true);
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(webrtcChannel, null);
    messenger.setMockMethodCallHandler(Native.channel, null);
  });

  test('republishing an active track restarts a stopped stats monitor with a fresh baseline', () async {
    final track = await LocalAudioTrack.create();
    await track.start();
    await track.onPublish();
    expect(track.isMonitoring, isTrue);

    // A full reconnect: getStats failed on the closed connection and stopped the monitor, and the
    // last sample came from the old sender.
    track.stopMonitor();
    track.prevStats = AudioSenderStats('old-sender', 1000);

    // rePublishAllTracks publishes the same track again without unpublishing it first.
    await track.onPublish();
    expect(track.isMonitoring, isTrue);
    expect(track.prevStats, isNull);

    track.stopMonitor();
  });

  test('publishing a track that is not started does not start a stats monitor', () async {
    final track = await LocalAudioTrack.create();
    await track.onPublish();
    expect(track.isMonitoring, isFalse);
  });
}
