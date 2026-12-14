import 'package:flutter_test/flutter_test.dart';
import 'package:wimsy/xmpp/push_notifications.dart';
import 'package:xmpp_stone/xmpp_stone.dart';

IqStanza _discoItemsResult(List<String> jids) {
  final iq = IqStanza('1', IqStanzaType.RESULT);
  final query = XmppElement()..name = 'query';
  query.addAttribute(
    XmppAttribute('xmlns', 'http://jabber.org/protocol/disco#items'),
  );
  for (final jid in jids) {
    final item = XmppElement()..name = 'item';
    item.addAttribute(XmppAttribute('jid', jid));
    query.addChild(item);
  }
  iq.addChild(query);
  return iq;
}

IqStanza _discoInfoResult(List<String> features) {
  final iq = IqStanza('2', IqStanzaType.RESULT);
  final query = XmppElement()..name = 'query';
  query.addAttribute(
    XmppAttribute('xmlns', 'http://jabber.org/protocol/disco#info'),
  );
  for (final feature in features) {
    final featureElement = XmppElement()..name = 'feature';
    featureElement.addAttribute(XmppAttribute('var', feature));
    query.addChild(featureElement);
  }
  iq.addChild(query);
  return iq;
}

void main() {
  group('parseDiscoItemJids', () {
    test('extracts item jids from a disco#items result', () {
      final result = _discoItemsResult(['push.example.com', 'pubsub.example.com']);
      expect(
        parseDiscoItemJids(result),
        ['push.example.com', 'pubsub.example.com'],
      );
    });

    test('returns empty list for a non-result or mismatched namespace', () {
      expect(parseDiscoItemJids(null), isEmpty);
      final errorIq = IqStanza('1', IqStanzaType.ERROR);
      expect(parseDiscoItemJids(errorIq), isEmpty);
    });
  });

  group('parsePushServiceDiscoInfo', () {
    test('identifies a component advertising urn:xmpp:push:0', () {
      final result = _discoInfoResult([
        'http://jabber.org/protocol/disco#info',
        pushNamespace,
      ]);
      final candidate = parsePushServiceDiscoInfo('push.example.com', result);
      expect(candidate, isNotNull);
      expect(candidate!.jid, 'push.example.com');
    });

    test('ignores a component without the push feature', () {
      final result = _discoInfoResult(['http://jabber.org/protocol/disco#info']);
      final candidate = parsePushServiceDiscoInfo('other.example.com', result);
      expect(candidate, isNull);
    });

    test('returns null for a missing or error response', () {
      expect(parsePushServiceDiscoInfo('x', null), isNull);
      final errorIq = IqStanza('1', IqStanzaType.ERROR);
      expect(parsePushServiceDiscoInfo('x', errorIq), isNull);
    });
  });

  group('buildEnablePushIq', () {
    test('produces the correct namespace, jid, node, and no form when no token', () {
      final iq = buildEnablePushIq(
        pushJid: 'push.example.com',
        node: 'wimsy-node',
      );
      expect(iq.type, IqStanzaType.SET);
      final enable = iq.getChild('enable');
      expect(enable, isNotNull);
      expect(enable!.getAttribute('xmlns')?.value, pushNamespace);
      expect(enable.getAttribute('jid')?.value, 'push.example.com');
      expect(enable.getAttribute('node')?.value, 'wimsy-node');
      expect(enable.getChild('x'), isNull);
    });

    test('includes a jabber:x:data submit form carrying the token', () {
      final iq = buildEnablePushIq(
        pushJid: 'push.example.com',
        node: 'wimsy-node',
        token: 'abc123',
      );
      final enable = iq.getChild('enable')!;
      final form = enable.getChild('x');
      expect(form, isNotNull);
      expect(form!.getAttribute('xmlns')?.value, 'jabber:x:data');
      expect(form.getAttribute('type')?.value, 'submit');

      final fields = form.children.where((c) => c.name == 'field').toList();
      final tokenField = fields.firstWhere(
        (f) => f.getAttribute('var')?.value == pushTokenFormField,
      );
      expect(tokenField.getChild('value')?.textValue, 'abc123');

      final formTypeField = fields.firstWhere(
        (f) => f.getAttribute('var')?.value == 'FORM_TYPE',
      );
      expect(formTypeField.getChild('value')?.textValue, pushNamespace);
    });
  });

  group('buildDisablePushIq', () {
    test('produces the correct namespace, jid, and node', () {
      final iq = buildDisablePushIq(
        pushJid: 'push.example.com',
        node: 'wimsy-node',
      );
      expect(iq.type, IqStanzaType.SET);
      final disable = iq.getChild('disable');
      expect(disable, isNotNull);
      expect(disable!.getAttribute('xmlns')?.value, pushNamespace);
      expect(disable.getAttribute('jid')?.value, 'push.example.com');
      expect(disable.getAttribute('node')?.value, 'wimsy-node');
    });
  });

  group('NoopPushTokenProvider', () {
    test('always returns a null token', () async {
      const provider = NoopPushTokenProvider();
      expect(await provider.getToken(), isNull);
    });
  });

  group('PushNotificationManager', () {
    test('discoverPushService finds the item advertising urn:xmpp:push:0', () async {
      final sentIqs = <IqStanza>[];
      final manager = PushNotificationManager(
        sendIq: (iq) async {
          sentIqs.add(iq);
          if (iq.getChild('query')?.getAttribute('xmlns')?.value ==
              'http://jabber.org/protocol/disco#items') {
            return _discoItemsResult(['a.example.com', 'push.example.com']);
          }
          final target = iq.toJid?.userAtDomain;
          if (target == 'push.example.com') {
            return _discoInfoResult([pushNamespace]);
          }
          return _discoInfoResult(['some-other-feature']);
        },
        tokenProvider: const NoopPushTokenProvider(),
      );

      final candidate = await manager.discoverPushService('user@example.com');
      expect(candidate, isNotNull);
      expect(candidate!.jid, 'push.example.com');
      // disco#items against the bare domain, then disco#info per item.
      expect(sentIqs, hasLength(3));
    });

    test('enable() is a no-op when the token provider returns null', () async {
      final manager = PushNotificationManager(
        sendIq: (iq) async {
          if (iq.getChild('query')?.getAttribute('xmlns')?.value ==
              'http://jabber.org/protocol/disco#items') {
            return _discoItemsResult(['push.example.com']);
          }
          if (iq.getChild('query') != null) {
            return _discoInfoResult([pushNamespace]);
          }
          // No handler implements the Firebase config command, and the
          // <enable/> IQ should never be reached since the token is null.
          return null;
        },
        tokenProvider: const NoopPushTokenProvider(),
      );

      final result = await manager.enable('user@example.com');
      expect(result, isFalse);
    });

    test('enable() sends <enable/> once a push service and token are found', () async {
      final sentIqs = <IqStanza>[];
      final manager = PushNotificationManager(
        sendIq: (iq) async {
          sentIqs.add(iq);
          if (iq.getChild('query')?.getAttribute('xmlns')?.value ==
              'http://jabber.org/protocol/disco#items') {
            return _discoItemsResult(['push.example.com']);
          }
          if (iq.getChild('query') != null) {
            return _discoInfoResult([pushNamespace]);
          }
          if (iq.getChild('command') != null) {
            // No Firebase config command support: no matching result.
            return null;
          }
          // The <enable/> IQ itself.
          return IqStanza(iq.id!, IqStanzaType.RESULT);
        },
        tokenProvider: _FakeTokenProvider('token-xyz'),
      );

      final result = await manager.enable('user@example.com');
      expect(result, isTrue);
      final enableIq = sentIqs.last;
      final enable = enableIq.getChild('enable');
      expect(enable?.getAttribute('jid')?.value, 'push.example.com');
    });

    test('fetchFirebaseConfig parses a result form into a FirebaseClientConfig', () async {
      final manager = PushNotificationManager(
        sendIq: (iq) async {
          final iqResult = IqStanza(iq.id!, IqStanzaType.RESULT);
          final command = XmppElement()..name = 'command';
          command.addAttribute(
            XmppAttribute('xmlns', 'http://jabber.org/protocol/commands'),
          );
          final form = XmppElement()..name = 'x';
          form.addAttribute(XmppAttribute('xmlns', 'jabber:x:data'));
          form.addChild(_formField(firebaseSenderIdField, '12345'));
          form.addChild(_formField(firebaseWebApiKeyField, 'AIzaSy-fake'));
          command.addChild(form);
          iqResult.addChild(command);
          return iqResult;
        },
        tokenProvider: const NoopPushTokenProvider(),
      );

      final config = await manager.fetchFirebaseConfig('push.example.com');
      expect(config, isNotNull);
      expect(config!.senderId, '12345');
      expect(config.webApiKey, 'AIzaSy-fake');
    });

    test('fetchFirebaseConfig returns null when the component does not implement it', () async {
      final manager = PushNotificationManager(
        sendIq: (iq) async => null,
        tokenProvider: const NoopPushTokenProvider(),
      );

      expect(await manager.fetchFirebaseConfig('push.example.com'), isNull);
    });

    test('enable() passes the fetched FirebaseClientConfig to the token provider', () async {
      FirebaseClientConfig? receivedConfig;
      final manager = PushNotificationManager(
        sendIq: (iq) async {
          if (iq.getChild('query')?.getAttribute('xmlns')?.value ==
              'http://jabber.org/protocol/disco#items') {
            return _discoItemsResult(['push.example.com']);
          }
          if (iq.getChild('query') != null) {
            return _discoInfoResult([pushNamespace]);
          }
          if (iq.getChild('command') != null) {
            final iqResult = IqStanza(iq.id!, IqStanzaType.RESULT);
            final command = XmppElement()..name = 'command';
            command.addAttribute(
              XmppAttribute('xmlns', 'http://jabber.org/protocol/commands'),
            );
            final form = XmppElement()..name = 'x';
            form.addAttribute(XmppAttribute('xmlns', 'jabber:x:data'));
            form.addChild(_formField(firebaseSenderIdField, '999'));
            form.addChild(_formField(firebaseWebApiKeyField, 'server-key'));
            command.addChild(form);
            iqResult.addChild(command);
            return iqResult;
          }
          return IqStanza(iq.id!, IqStanzaType.RESULT);
        },
        tokenProvider: _RecordingTokenProvider((config) {
          receivedConfig = config;
        }),
      );

      final result = await manager.enable('user@example.com');
      expect(result, isTrue);
      expect(receivedConfig, isNotNull);
      expect(receivedConfig!.senderId, '999');
      expect(receivedConfig!.webApiKey, 'server-key');
    });
  });
}

XmppElement _formField(String variable, String value) {
  final field = XmppElement()..name = 'field';
  field.addAttribute(XmppAttribute('var', variable));
  final valueElement = XmppElement()..name = 'value';
  valueElement.textValue = value;
  field.addChild(valueElement);
  return field;
}

class _FakeTokenProvider implements PushTokenProvider {
  _FakeTokenProvider(this._token);

  final String _token;

  @override
  Future<String?> getToken([FirebaseClientConfig? firebaseConfig]) async =>
      _token;

  @override
  Stream<String> get tokenRefreshStream => const Stream.empty();
}

class _RecordingTokenProvider implements PushTokenProvider {
  _RecordingTokenProvider(this._onGetToken);

  final void Function(FirebaseClientConfig? config) _onGetToken;

  @override
  Future<String?> getToken([FirebaseClientConfig? firebaseConfig]) async {
    _onGetToken(firebaseConfig);
    return 'recorded-token';
  }

  @override
  Stream<String> get tokenRefreshStream => const Stream.empty();
}
