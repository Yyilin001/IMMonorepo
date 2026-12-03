import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:im_flutter_sdk/im_flutter_sdk.dart';
import 'package:im_flutter_sdk/src/messages.g.dart' as wire;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('repeated creates retain their revision and snapshot operations take no chat key', () async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <List<Object?>>[];
    final rows = <String, wire.ImFavoriteMessage>{};
    for (final method in [
      'open',
      'createFavorite',
      'favorites',
      'favoriteDetail',
      'exportFavoriteAttachment',
      'deleteFavorite',
      'close',
    ]) {
      final channel = BasicMessageChannel<Object?>(
        'dev.flutter.pigeon.im_flutter_sdk.ImHost.$method',
        wire.ImHost.pigeonChannelCodec,
      );
      messenger.setMockDecodedMessageHandler<Object?>(channel, (args) async {
        final params = args as List? ?? [];
        switch (method) {
          case 'createFavorite':
            calls.add([method, ...params]);
            final id = 'copy-${rows.length}';
            rows[id] = wire.ImFavoriteMessage(
              id: id,
              sourceName: '原会话',
              senderName: '原昵称',
              text: '所见的内容',
              messageTimeMS: 10,
              savedAtMS: 20,
              state: 'saved',
              replyPreview: '当时的引用',
              entities: [],
              attachments: [
                wire.ImFavoriteAttachment(
                  id: 'saved-media',
                  name: '说明.txt',
                  contentType: 'text/plain',
                  byteCount: 2,
                ),
              ],
            );
          case 'favorites':
            return [
              wire.ImFavorites(messages: rows.values.toList(), hasMore: false),
            ];
          case 'favoriteDetail':
            calls.add([method, ...params]);
            return [rows[params.single]];
          case 'exportFavoriteAttachment':
            calls.add([method, ...params]);
          case 'deleteFavorite':
            calls.add([method, ...params]);
            rows.remove(params.single);
        }
        return [null];
      });
      addTearDown(() => messenger.setMockDecodedMessageHandler(channel, null));
    }
    final client = await ImClient.open(
      accountUrl: Uri.parse('https://example.test'),
      gatewayHost: 'example.test',
      gatewayPort: 7443,
    );
    await client.createFavorite('room', 'message', 4);
    await client.createFavorite('room', 'message', 4);
    final page = await client.favorites();
    expect(page.messages.map((m) => m.id), ['copy-0', 'copy-1']);
    final detail = (await client.favoriteDetail('copy-1'))!;
    expect(detail.replyPreview, '当时的引用');
    expect(detail.attachments.single.name, '说明.txt');
    await client.exportFavoriteAttachment(
      detail.id,
      detail.attachments.single.id,
      '/user/temp/a',
    );
    await client.deleteFavorite('copy-0');
    expect(await client.favoriteDetail('copy-0'), isNull);
    expect((await client.favorites()).messages.single.id, 'copy-1');
    expect(calls, [
      ['createFavorite', 'room', 'message', 4],
      ['createFavorite', 'room', 'message', 4],
      ['favoriteDetail', 'copy-1'],
      ['exportFavoriteAttachment', 'copy-1', 'saved-media', '/user/temp/a'],
      ['deleteFavorite', 'copy-0'],
      ['favoriteDetail', 'copy-0'],
    ]);
    await client.close();
  });
}
