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

@Timeout(Duration(seconds: 5))
library;

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;

import 'package:livekit_client/src/core/transport.dart' show Transport;
import 'package:livekit_client/src/exceptions.dart' show NegotiationError;
import 'package:livekit_client/src/internal/types.dart' show RTCOfferOptions;
import 'package:livekit_client/src/options.dart' show ConnectOptions;
import '../mock/peerconnection_mock.dart';

class _RejectingPeerConnection extends MockPeerConnection {
  @override
  Future<void> setLocalDescription(rtc.RTCSessionDescription description) async {
    throw Exception('The order of m-lines in subsequent offer doesn\'t match order from previous offer/answer.');
  }
}

Future<rtc.RTCPeerConnection> _createRejecting(
  Map<String, dynamic> configuration, [
  Map<String, dynamic>? constraints,
]) async => _RejectingPeerConnection();

class _RejectAfterAnswerPeerConnection extends MockPeerConnection {
  bool rejectLocal = false;

  @override
  Future<void> setLocalDescription(rtc.RTCSessionDescription description) async {
    if (rejectLocal) {
      throw Exception('The order of m-lines in subsequent offer doesn\'t match order from previous offer/answer.');
    }
    await super.setLocalDescription(description);
  }
}

/// A peer connection whose remote description takes a while to read, the way
/// a platform call does when the native side is busy.
class _SlowRemoteDescriptionPeerConnection extends MockPeerConnection {
  @override
  Future<rtc.RTCSessionDescription?> getRemoteDescription() async {
    await Future<void>.delayed(const Duration(milliseconds: 20));
    return super.getRemoteDescription();
  }
}

/// Tracks the signaling state the way a real peer connection does, including rollback, and can
/// reject the previous answer the way iOS does once the pending offer has an extra m-line.
class _StaleAnswerPeerConnection extends MockPeerConnection {
  rtc.RTCSignalingState state = rtc.RTCSignalingState.RTCSignalingStateStable;
  rtc.RTCSessionDescription? local;
  rtc.RTCSessionDescription? stableLocal;
  rtc.RTCSessionDescription? remote;
  bool rejectReappliedAnswer = false;
  bool rejectRollback = false;
  int rollbacks = 0;
  int iceRestarts = 0;

  @override
  rtc.RTCSignalingState? get signalingState => state;

  @override
  Future<rtc.RTCSignalingState?> getSignalingState() async => state;

  @override
  Future<rtc.RTCSessionDescription?> getLocalDescription() async => local;

  @override
  Future<rtc.RTCSessionDescription?> getRemoteDescription() async => remote;

  @override
  Future<void> setLocalDescription(rtc.RTCSessionDescription description) async {
    if (description.type == 'rollback') {
      if (rejectRollback) throw Exception('rollback is not supported');
      if (state != rtc.RTCSignalingState.RTCSignalingStateHaveLocalOffer) throw Exception('nothing to roll back');
      rollbacks++;
      local = stableLocal;
      state = rtc.RTCSignalingState.RTCSignalingStateStable;
      return;
    }
    local = description;
    state = rtc.RTCSignalingState.RTCSignalingStateHaveLocalOffer;
  }

  @override
  Future<void> setRemoteDescription(rtc.RTCSessionDescription description) async {
    if (rejectReappliedAnswer && identical(description, remote)) {
      throw Exception("The order of m-lines in answer doesn't match order in offer. Rejecting answer.");
    }
    remote = description;
    stableLocal = local;
    state = rtc.RTCSignalingState.RTCSignalingStateStable;
  }

  @override
  Future<void> restartIce() async => iceRestarts++;
}

void main() {
  group('Transport.negotiate', () {
    test('sends an offer that was requested while the answer to the previous one is applied', () async {
      final pc = _SlowRemoteDescriptionPeerConnection();
      final transport = await Transport.create(
        (Map<String, dynamic> configuration, [Map<String, dynamic>? constraints]) async => pc,
        connectOptions: const ConnectOptions(),
      );
      addTearDown(transport.dispose);
      final offers = <rtc.RTCSessionDescription>[];
      transport.onOffer = offers.add;

      // The first track is offered and waits for its answer.
      await transport.createAndSendOffer();
      expect(offers, hasLength(1));

      // A second track asks for an offer while the first one is still pending,
      // and the answer lands before that request has finished deciding to wait.
      final second = transport.createAndSendOffer();
      await transport.setRemoteDescription(rtc.RTCSessionDescription('v=0', 'answer'));
      await second;
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(offers, hasLength(2), reason: 'the second track was never offered');
      expect(transport.renegotiate, isFalse);
    });

    test('reports a failed offer to onNegotiationError instead of leaking an unhandled error', () async {
      final uncaught = <Object>[];
      final reported = Completer<Object>();

      await runZonedGuarded(() async {
        final transport = await Transport.create(_createRejecting, connectOptions: const ConnectOptions());
        addTearDown(transport.dispose);
        transport.onOffer = (_) {};
        transport.onNegotiationError = reported.complete;

        transport.negotiate(null);

        // Outlast the debounce and the rejected setLocalDescription.
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }, (error, stack) => uncaught.add(error));

      expect(uncaught, isEmpty);
      expect(reported.isCompleted, isTrue);
      expect(await reported.future, isA<NegotiationError>());
    });

    test('does not report when the offer is sent', () async {
      final offers = <rtc.RTCSessionDescription>[];
      final transport = await Transport.create(MockPeerConnection.create, connectOptions: const ConnectOptions());
      addTearDown(transport.dispose);
      transport.onOffer = offers.add;
      transport.onNegotiationError = (error) => fail('unexpected negotiation error: $error');

      transport.negotiate(null);
      await Future<void>.delayed(const Duration(milliseconds: 200));

      expect(offers, hasLength(1));
    });

    test('reports a failed deferred offer to onNegotiationError', () async {
      final pc = _RejectAfterAnswerPeerConnection();
      final transport = await Transport.create(
        (Map<String, dynamic> configuration, [Map<String, dynamic>? constraints]) async => pc,
        connectOptions: const ConnectOptions(),
      );
      addTearDown(transport.dispose);
      transport.onOffer = (_) {};
      final reported = Completer<Object>();
      transport.onNegotiationError = reported.complete;

      // An offer is already waiting for its answer, so the next one is deferred.
      await pc.setLocalDescription(await pc.createOffer());
      await transport.createAndSendOffer();
      expect(transport.renegotiate, isTrue);

      pc.rejectLocal = true;
      await transport.setRemoteDescription(rtc.RTCSessionDescription('v=0', 'answer'));

      expect(reported.isCompleted, isTrue);
      expect(await reported.future, isA<NegotiationError>());
    });

    test('throws from setRemoteDescription when a deferred offer fails and no handler is set', () async {
      final pc = _RejectAfterAnswerPeerConnection();
      final transport = await Transport.create(
        (Map<String, dynamic> configuration, [Map<String, dynamic>? constraints]) async => pc,
        connectOptions: const ConnectOptions(),
      );
      addTearDown(transport.dispose);
      transport.onOffer = (_) {};

      await pc.setLocalDescription(await pc.createOffer());
      await transport.createAndSendOffer();
      expect(transport.renegotiate, isTrue);

      pc.rejectLocal = true;
      await expectLater(
        transport.setRemoteDescription(rtc.RTCSessionDescription('v=0', 'answer')),
        throwsA(isA<NegotiationError>()),
      );
    });

    test('still throws from a direct createAndSendOffer', () async {
      final transport = await Transport.create(_createRejecting, connectOptions: const ConnectOptions());
      addTearDown(transport.dispose);
      transport.onOffer = (_) {};
      transport.onNegotiationError = (error) => fail('unexpected negotiation error: $error');

      await expectLater(transport.createAndSendOffer(), throwsA(isA<NegotiationError>()));
    });
  });

  group('Transport.setRemoteDescription duplicate answers', () {
    Future<(Transport, MockPeerConnection)> makeTransport() async {
      final pc = MockPeerConnection();
      final transport = await Transport.create(
        (Map<String, dynamic> configuration, [Map<String, dynamic>? constraints]) async => pc,
        connectOptions: const ConnectOptions(),
      );
      addTearDown(transport.dispose);
      transport.onOffer = (_) {};
      return (transport, pc);
    }

    test('ignores a second copy of an answer that was already applied', () async {
      final (transport, pc) = await makeTransport();

      await transport.createAndSendOffer();
      expect(pc.signalingState, rtc.RTCSignalingState.RTCSignalingStateHaveLocalOffer);

      await transport.setRemoteDescription(rtc.RTCSessionDescription('v=0\r\nfirst', 'answer'));
      expect(pc.signalingState, rtc.RTCSignalingState.RTCSignalingStateStable);

      // A proxy (or a server retry) can deliver a second copy of the answer that
      // was already applied. There is no local offer left to answer, so applying
      // it again is invalid. The payload differs only so the test can tell.
      await transport.setRemoteDescription(rtc.RTCSessionDescription('v=0\r\nduplicate', 'answer'));

      final remote = await pc.getRemoteDescription();
      expect(
        remote?.sdp,
        'v=0\r\nfirst',
        reason: 'duplicate answer was applied to the peer connection',
      );
    });

    test('still applies the answer to a pending offer', () async {
      final (transport, pc) = await makeTransport();

      await transport.createAndSendOffer();
      expect(pc.signalingState, rtc.RTCSignalingState.RTCSignalingStateHaveLocalOffer);

      await transport.setRemoteDescription(rtc.RTCSessionDescription('v=0\r\nwanted', 'answer'));

      final remote = await pc.getRemoteDescription();
      expect(remote?.sdp, 'v=0\r\nwanted');
    });

    test('still applies a remote offer while in stable', () async {
      final (transport, pc) = await makeTransport();

      // Only answers are gated; a remote offer in stable is normal subscriber traffic.
      await transport.setRemoteDescription(rtc.RTCSessionDescription('v=0\r\nremote-offer', 'offer'));

      final remote = await pc.getRemoteDescription();
      expect(remote?.sdp, 'v=0\r\nremote-offer');
    });
  });

  group('Transport ICE restart with a pending offer', () {
    Future<(Transport, _StaleAnswerPeerConnection, List<rtc.RTCSessionDescription>)> makeTransport() async {
      final pc = _StaleAnswerPeerConnection();
      final transport = await Transport.create(
        (Map<String, dynamic> configuration, [Map<String, dynamic>? constraints]) async => pc,
        connectOptions: const ConnectOptions(),
      );
      addTearDown(transport.dispose);
      final offers = <rtc.RTCSessionDescription>[];
      transport.onOffer = offers.add;

      // The data channel offer is answered, then the mic publish offer goes out and the network
      // drops before its answer arrives.
      await transport.createAndSendOffer();
      await transport.setRemoteDescription(rtc.RTCSessionDescription('v=0\r\ndata-only', 'answer'));
      await transport.createAndSendOffer();
      expect(pc.state, rtc.RTCSignalingState.RTCSignalingStateHaveLocalOffer);
      return (transport, pc, offers);
    }

    test('re-applies the last answer when it still fits the pending offer', () async {
      final (transport, pc, offers) = await makeTransport();

      await transport.createAndSendOffer(const RTCOfferOptions(iceRestart: true));

      expect(pc.rollbacks, 0);
      expect(pc.iceRestarts, 1);
      expect(offers, hasLength(3));
      expect(pc.state, rtc.RTCSignalingState.RTCSignalingStateHaveLocalOffer);
    });

    test('rolls back the pending offer when the last answer no longer fits it', () async {
      final (transport, pc, offers) = await makeTransport();
      pc.rejectReappliedAnswer = true;

      await transport.createAndSendOffer(const RTCOfferOptions(iceRestart: true));

      expect(pc.rollbacks, 1);
      expect(pc.iceRestarts, 1);
      expect(offers, hasLength(3), reason: 'the ICE restart offer was not sent');
      expect(pc.state, rtc.RTCSignalingState.RTCSignalingStateHaveLocalOffer);

      // The restart offer is answered and the transport is back to stable.
      await transport.setRemoteDescription(rtc.RTCSessionDescription('v=0\r\nrestart', 'answer'));
      expect(pc.state, rtc.RTCSignalingState.RTCSignalingStateStable);
      expect(transport.restartingIce, isFalse);
    });

    test('still throws when the answer is rejected and rollback fails', () async {
      final (transport, pc, offers) = await makeTransport();
      pc.rejectReappliedAnswer = true;
      pc.rejectRollback = true;

      await expectLater(
        transport.createAndSendOffer(const RTCOfferOptions(iceRestart: true)),
        throwsA(isA<Exception>()),
      );
      expect(offers, hasLength(2));
    });
  });
}
