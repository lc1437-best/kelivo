import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../core/models/sidebar_layout.dart';

/// Exclusive content shown by the mobile sidebar.
enum MobileSidebarMode { conversations, assistants, preview }

class MobileSidebarLayout extends StatelessWidget {
  const MobileSidebarLayout({
    super.key,
    required this.mode,
    required this.layout,
    required this.blocks,
    required this.conversationSliver,
    required this.semanticChildCount,
    required this.assistantId,
    required this.conversationController,
    required this.assistantList,
    this.newChat,
    this.header,
    this.footer,
    this.updateCard,
    this.fade,
  });

  final MobileSidebarMode mode;
  final SidebarLayout layout;
  final Map<SidebarBlock, Widget> blocks;

  /// Conversation rows for the active or previewed assistant.
  final Widget conversationSliver;
  final int semanticChildCount;
  final String? assistantId;
  final ScrollController conversationController;

  /// Exclusive assistant picker content shown only in [MobileSidebarMode.assistants].
  final Widget assistantList;

  /// Optional New Chat row pinned above the list.
  final Widget? newChat;
  final Widget? header;
  final Widget? footer;
  final Widget? updateCard;
  final Widget? fade;

  @override
  Widget build(BuildContext context) {
    final top = <Widget>[if (header != null) header!];
    final bottom = <Widget>[];
    var hasTopBlocks = false;
    var placedNewChat = false;
    for (final block in layout.visibleOrder) {
      final child = blocks[block];
      if (child == null) continue;
      final section = layout.isBelowConversations(block) ? bottom : top;
      if (!layout.isBelowConversations(block)) hasTopBlocks = true;
      section.add(child);
      if (block == SidebarBlock.assistant && newChat != null) {
        section.add(newChat!);
        placedNewChat = true;
      }
    }
    if (newChat != null && !placedNewChat) {
      top.insert(header != null ? 1 : 0, newChat!);
      hasTopBlocks = true;
    }
    if (footer != null) bottom.add(footer!);
    final fade = bottom.isNotEmpty ? this.fade : null;
    if (updateCard != null) bottom.insert(0, updateCard!);

    final showingAssistants = mode == MobileSidebarMode.assistants;
    final content = CustomScrollView(
      controller: conversationController,
      primary: false,
      semanticChildCount: showingAssistants ? null : semanticChildCount,
      slivers: showingAssistants
          ? [SliverToBoxAdapter(child: assistantList)]
          : [conversationSliver],
    );

    return CustomMultiChildLayout(
      delegate: _SidebarRegions(hasTopBlocks),
      children: [
        LayoutId(
          id: _Region.top,
          child: _FixedBlocks(children: top),
        ),
        LayoutId(
          id: _Region.list,
          child: Stack(
            fit: StackFit.expand,
            children: [
              content,
              if (fade != null)
                Positioned(left: 0, right: 0, bottom: 0, child: fade),
            ],
          ),
        ),
        LayoutId(
          id: _Region.bottom,
          child: _FixedBlocks(reverse: true, children: bottom),
        ),
      ],
    );
  }
}

class _FixedBlocks extends StatelessWidget {
  const _FixedBlocks({required this.children, this.reverse = false});

  final List<Widget> children;
  final bool reverse;

  @override
  Widget build(BuildContext context) => SingleChildScrollView(
    primary: false,
    reverse: reverse,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: children,
    ),
  );
}

enum _Region { top, list, bottom }

double _minimumListHeight(double height) => math.min(100.0, height / 3);

class _SidebarRegions extends MultiChildLayoutDelegate {
  _SidebarRegions(this.hasTopBlocks);

  final bool hasTopBlocks;

  @override
  void performLayout(Size size) {
    final fixedHeight = size.height - _minimumListHeight(size.height);
    final topReserve = hasTopBlocks ? math.min(100.0, fixedHeight / 2) : 0.0;
    final fixed = BoxConstraints.tightFor(width: size.width);
    final bottom = layoutChild(
      _Region.bottom,
      fixed.copyWith(maxHeight: fixedHeight - topReserve),
    );
    final top = layoutChild(
      _Region.top,
      fixed.copyWith(maxHeight: fixedHeight - bottom.height),
    );
    final listHeight = math.max(0.0, size.height - top.height - bottom.height);
    layoutChild(
      _Region.list,
      BoxConstraints.tightFor(width: size.width, height: listHeight),
    );
    positionChild(_Region.top, Offset.zero);
    positionChild(_Region.list, Offset(0, top.height));
    positionChild(_Region.bottom, Offset(0, size.height - bottom.height));
  }

  @override
  bool shouldRelayout(covariant _SidebarRegions oldDelegate) =>
      hasTopBlocks != oldDelegate.hasTopBlocks;
}
