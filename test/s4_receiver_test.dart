import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:chimera_companion/signage/s4_receiver.dart';
import 'package:flutter_test/flutter_test.dart';

import 'tls_fixture.dart';

void main() {
  final local = InternetAddress.loopbackIPv4;
  late TlsFixture tls;
  late HttpServer upstream;
  late HttpClient client;
  late S4Receiver receiver;
  late Uri origin;
  Future<void> configure({Set<InternetAddress>? peers, Uri? target}) =>
      receiver.configure(
        bindAddress: local,
        port: 0,
        allowedPeers: peers ?? {local},
        locationOrigin: target ?? origin,
      );

  Future<HttpClientResponse> send({
    String path = S4Receiver.path,
    String method = 'POST',
    List<int>? bytes,
    bool chunked = false,
  }) async {
    final request = await client.openUrl(
      method,
      Uri.parse('http://127.0.0.1:${receiver.boundPort}$path'),
    );
    request.headers.set('SOAPAction', '"Report"');
    request.headers.contentType = ContentType.parse('application/soap+xml');
    request.headers.set('authorization', 'fixture');
    if (bytes != null) {
      if (!chunked) request.contentLength = bytes.length;
      request.add(bytes);
    }
    return request.close();
  }

  setUpAll(() async {
    tls = await TlsFixture.create();
  });
  tearDownAll(() => tls.directory.delete(recursive: true));
  setUp(() async {
    upstream = await HttpServer.bindSecure(local, 0, tls.serverContext);
    origin = Uri.parse('https://127.0.0.1:${upstream.port}');
    receiver = S4Receiver(upstreamTrust: tls.clientContext);
    client = HttpClient();
    await configure();
  });
  tearDown(() async {
    client.close(force: true);
    await receiver.stop();
    await upstream.close(force: true);
  });

  test(
    'relays SOAP bytes, action, media type and status to the configured HTTPS path',
    () async {
      final bytes = [0, 60, 127, 255];
      final observed = upstream.first.then((request) async {
        expect(request.uri.toString(), S4Receiver.path);
        expect(request.method, 'POST');
        expect(request.headers.value('soapaction'), '"Report"');
        expect(request.headers.contentType?.mimeType, 'application/soap+xml');
        expect(request.headers.value('authorization'), isNull);
        expect(await request.fold(<int>[], (a, b) => a..addAll(b)), bytes);
        request.response.statusCode = 202;
        request.response.headers.contentType = ContentType.parse('text/xml');
        request.response.write('<ack/>');
        await request.response.close();
      });
      final response = await send(bytes: bytes);
      expect(response.statusCode, 202);
      expect(response.headers.contentType?.mimeType, 'text/xml');
      expect(await utf8.decoder.bind(response).join(), '<ack/>');
      await observed;
    },
  );
  test(
    'rejects other routes, query strings, methods and revoked peers locally',
    () async {
      expect((await send(path: '/')).statusCode, 404);
      expect(
        (await send(path: '${S4Receiver.path}?location=elsewhere')).statusCode,
        404,
      );
      expect((await send(method: 'GET')).statusCode, 405);
      final port = receiver.boundPort;
      await configure(peers: {InternetAddress('192.168.1.123')});
      expect(receiver.boundPort, port);
      expect((await send()).statusCode, 403);
      await configure();
      expect((await send(method: 'GET')).statusCode, 405);
    },
  );
  test(
    'rejects oversized declared and streamed requests before forwarding',
    () async {
      final bytes = Uint8List(1024 * 1024 + 1);
      expect((await send(bytes: bytes)).statusCode, 413);
      expect((await send(bytes: bytes, chunked: true)).statusCode, 413);
    },
  );
  test('rejects redirects and bounds upstream responses', () async {
    var count = 0;
    upstream.listen((request) async {
      count++;
      if (count == 1) {
        request.response.statusCode = 307;
        request.response.headers.set('location', origin.resolve('/redirect'));
      } else {
        request.response.add(Uint8List(1024 * 1024 + 1));
      }
      await request.response.close();
    });
    expect((await send()).statusCode, 502);
    expect((await send()).statusCode, 502);
    expect(count, 2);
  });
  test('validates certificate trust before delivering a report', () async {
    await receiver.stop();
    receiver = S4Receiver();
    upstream.listen((request) => fail("Untrusted TLS accepted"));
    await configure();
    expect((await send()).statusCode, 502);
  });
  test('rejects unsafe settings and honors configure/stop ordering', () async {
    for (final target in [
      'http://example.test',
      'https://a@example.test',
      'https://example.test/other',
      'https://example.test?route=elsewhere',
    ]) {
      await expectLater(
        configure(target: Uri.parse(target)),
        throwsArgumentError,
      );
    }
    await expectLater(configure(peers: {}), throwsArgumentError);
    await expectLater(
      receiver.configure(
        bindAddress: InternetAddress.anyIPv4,
        port: 0,
        allowedPeers: {local},
        locationOrigin: origin,
      ),
      throwsArgumentError,
    );
    await Future.wait([receiver.stop(), configure(), receiver.stop()]);
    expect(receiver.boundPort, isNull);
    await configure();
    expect((await send(method: 'GET')).statusCode, 405);
  });
}
