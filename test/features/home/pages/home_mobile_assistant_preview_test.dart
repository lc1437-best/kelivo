import 'package:Kelivo/core/providers/assistant_provider.dart';
import 'package:Kelivo/core/services/chat/chat_service.dart';
import 'package:Kelivo/features/home/pages/home_mobile_layout.dart';
import 'package:Kelivo/features/home/pages/home_page.dart';
import 'package:Kelivo/features/home/widgets/message_list_view.dart';
import 'package:Kelivo/l10n/app_localizations.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import '../../../support/home_page_test_app.dart';

void main() {
  testWidgets(
    'mobile preview New Chat commits the inactive assistant and creates the conversation under it',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('haptic_feedback'),
        (_) async => null,
      );

      await pumpHomePage(
        tester,
        home: const HomePage(),
        seed: (chat, assistantId) async {
          // Unbound at creation; it follows whichever assistant is selected.
          final conversation = await chat.createConversation(
            title: 'Current topic',
          );
          await chat.addMessage(
            conversationId: conversation.id,
            role: 'user',
            content: 'Hello',
          );
        },
      );

      final homeContext = tester.element(find.byType(HomePage));
      final assistants = homeContext.read<AssistantProvider>();
      final chat = homeContext.read<ChatService>();
      final l10n = AppLocalizations.of(homeContext)!;
      late String currentId;
      late String targetId;
      // Business writes are serialized through futures created in the test's
      // fake-async zone, so drive them with pumped frames rather than runAsync.
      await finishHomeIo(tester, () async {
        currentId = await assistants.addAssistant(name: 'Current');
        await assistants.setCurrentAssistant(currentId);
        targetId = await assistants.addAssistant(name: 'Target');
        await chat.createConversation(
          title: 'Target topic',
          assistantId: targetId,
        );
      }());
      await tester.pumpAndSettle();

      HomeMobileScaffold home() =>
          tester.widget<HomeMobileScaffold>(find.byType(HomeMobileScaffold));
      final drawer = home().drawerController;
      expect(drawer.isClosed, isTrue);

      final currentName = assistants.assistants
          .firstWhere((assistant) => assistant.id == currentId)
          .name;
      home().onToggleDrawer();
      await tester.pumpAndSettle();
      expect(drawer.isOpen, isTrue);
      expect(find.text('Current topic').hitTestable(), findsOneWidget);
      expect(find.text('Target topic'), findsNothing);

      // The active assistant's chevron opens the exclusive assistant list.
      await tester.tap(find.text(currentName).hitTestable().first);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('mobile-assistant-list')),
        findsOneWidget,
      );
      // The main chat behind the drawer keeps its own title; only the
      // drawer's hit-testable content matters here.
      expect(find.text('Current topic').hitTestable(), findsNothing);

      // Previewing Target must not switch the main chat yet.
      await tester.tap(find.text('Target').hitTestable());
      await tester.pumpAndSettle();
      expect(assistants.currentAssistantId, currentId);
      expect(drawer.isOpen, isTrue);
      expect(find.text('Target topic').hitTestable(), findsOneWidget);
      // The main chat behind the drawer keeps its own title; only the
      // drawer's hit-testable content matters here.
      expect(find.text('Current topic').hitTestable(), findsNothing);
      expect(find.text(l10n.titleForLocale).hitTestable(), findsOneWidget);

      final previousId = home().conversationId;
      await tester.tap(find.byKey(const ValueKey('mobile-new-chat')));
      await pumpHomeUntil(tester, () {
        final currentId = home().conversationId;
        return currentId != null && currentId != previousId && drawer.isClosed;
      });

      expect(assistants.currentAssistantId, targetId);
      final newId = home().conversationId!;
      expect(newId, isNot(previousId));
      // A fresh chat before its first send is a draft conversation, so read it
      // through getConversation rather than the listed-conversations snapshot.
      final created = chat.getConversation(newId);
      expect(created, isNotNull);
      expect(created!.assistantId, targetId);
      expect(drawer.isClosed, isTrue);
      expect(find.byType(MessageListView), findsOneWidget);
      expect(tester.takeException(), isNull);

      // The next open is a clean conversation mode for the new active assistant.
      home().onToggleDrawer();
      await tester.pumpAndSettle();
      expect(drawer.isOpen, isTrue);
      expect(find.byKey(const ValueKey('mobile-assistant-list')), findsNothing);
      expect(find.text('Target topic').hitTestable(), findsOneWidget);
      // The main chat behind the drawer keeps its own title; only the
      // drawer's hit-testable content matters here.
      expect(find.text('Current topic').hitTestable(), findsNothing);
      expect(find.text('Target').hitTestable(), findsOneWidget);
    },
  );
}
