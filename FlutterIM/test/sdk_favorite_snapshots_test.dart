import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:im_flutter_sdk/src/messages.g.dart' as wire;
import 'package:local_im/ui/workspace.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets(
    'a favorite opens its frozen version and deletes only the selected copy',
    (tester) async {
      final messenger = tester.binding.defaultBinaryMessenger;
      final rows = {
        for (final id in ['first', 'second'])
          id: wire.ImFavoriteMessage(
            id: id,
            sourceName: '旧会话名',
            senderName: '旧昵称',
            text: '冻结正文',
            messageTimeMS: 1000,
            savedAtMS: 2000,
            state: 'saved',
            replyPreview: '冻结引用',
            entities: [],
            attachments: [
              wire.ImFavoriteAttachment(
                id: '独立附件',
                name: '说明.txt',
                contentType: 'text/plain',
                byteCount: 3,
              ),
            ],
          ),
      };
      final reads = <String>[], deletes = <String>[];
      var firstUpdate = true;
      for (final method in [
        'open',
        'restore',
        'status',
        'setForeground',
        'connect',
        'directory',
        'openWindow',
        'nextUpdate',
        'favorites',
        'favoriteDetail',
        'deleteFavorite',
        'closeWindow',
        'close',
      ]) {
        final channel = BasicMessageChannel<Object?>(
          'dev.flutter.pigeon.im_flutter_sdk.ImHost.$method',
          wire.ImHost.pigeonChannelCodec,
        );
        messenger.setMockDecodedMessageHandler<Object?>(channel, (args) async {
          switch (method) {
            case 'restore':
              return [wire.ImSession(state: 'ready', userId: 'user')];
            case 'status':
              return [wire.ImSession(state: 'connected', userId: 'user')];
            case 'openWindow':
              return ['main'];
            case 'nextUpdate':
              if (firstUpdate) {
                firstUpdate = false;
                return [
                  wire.WindowView(
                    conversations: [],
                    messages: [],
                    hasOlder: false,
                    isLatest: true,
                  ),
                ];
              }
              return Completer<Object?>().future;
            case 'directory':
              return [
                wire.DirectoryPage(
                  entries: [],
                  moreContacts: false,
                  moreGroups: false,
                ),
              ];
            case 'favorites':
              return [
                wire.ImFavorites(
                  messages: rows.values.toList(),
                  hasMore: false,
                ),
              ];
            case 'favoriteDetail':
              final id = (args as List).single as String;
              reads.add(id);
              return [rows[id]];
            case 'deleteFavorite':
              final id = (args as List).single as String;
              deletes.add(id);
              rows.remove(id);
          }
          return [null];
        });
        addTearDown(
          () => messenger.setMockDecodedMessageHandler(channel, null),
        );
      }
      await tester.pumpWidget(const MaterialApp(home: SdkWorkspace()));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('nav-me')));
      await tester.pumpAndSettle();
      final link = find.byKey(const Key('favorites'));
      await tester.ensureVisible(link);
      await tester.tap(link);
      await tester.pumpAndSettle();
      expect(find.text('冻结正文'), findsNWidgets(2));
      await tester.tap(find.byKey(const Key('favorite-second')));
      await tester.pumpAndSettle();
      expect(reads, ['second']);
      expect(find.text('旧昵称'), findsOneWidget);
      expect(find.text('↪ 冻结引用'), findsOneWidget);
      expect(find.text('说明.txt'), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      final first = find.byKey(const Key('favorite-first'));
      await tester.tap(
        find.descendant(of: first, matching: find.byTooltip('删除这份收藏')),
      );
      await tester.pumpAndSettle();
      expect(deletes, ['first']);
      expect(first, findsNothing);
      expect(find.byKey(const Key('favorite-second')), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    },
  );
}
