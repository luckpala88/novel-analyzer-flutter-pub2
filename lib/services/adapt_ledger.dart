import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../state/app_state.dart';
import '../utils/v469_style.dart';
import '../widgets/content_font.dart';
import '../widgets/v119_ui.dart';
import 'scene_stream.dart';

/// v1771：改编账本——改编/续写弧线条目生成完成后，用条目全文对账滚动。
/// 复用拆解侧对账链（reconcileStateLedger + LedgerStore），基准=上一条已改编
/// 弧线的快照（重生成幂等：始终从N-1快照重算不叠加）。结果存
/// worldBook.adaptLedger[弧线号]，随worldbook.json存盘/备份/同步。
/// 账本人名=原著名（与条目同规，显示/导出由映射表换名）。
Future<bool> reconcileAdaptLedger({
  required AppState state,
  required int arcNum,
  required void Function(String msg) log,
}) async {
  final wb = state.worldBook;
  if (wb == null) return false;
  var content = '';
  wb.entries.forEach((k, e) {
    if (e.arcKey == '$arcNum' && (e.sceneTag == null || e.sceneTag!.isEmpty)) {
      if (content.isEmpty) content = e.content ?? '';
    }
  });
  if (content.trim().isEmpty) {
    log('⚠ 弧线$arcNum无弧线总结条目——改编账本跳过');
    return false;
  }
  final block = buildAdaptLedgerBlock(content);
  final prev = state.adaptLedgerBefore(arcNum);
  final store = LedgerStore(
    List.of(prev?['entities'] ?? const []),
    List.of(prev?['fore'] ?? const []),
  );
  final ok = await reconcileStateLedger(
    state: state,
    parts: const {},
    log: (m) => log(m.replaceAll('世界状态账本', '改编账本')),
    extStore: store,
    rawPartBlock: block,
    arcNumOverride: arcNum,
    intro: '刚完成弧线$arcNum的改编条目（改编后世界的剧情），更新改编后世界状态账本：',
  );
  if (!ok) {
    log('⚠ 弧线$arcNum改编账本未更新（沿用上一版）');
    return false;
  }
  wb.adaptLedger['$arcNum'] = {'entities': store.ledger, 'fore': store.fore};
  // v1868：快照只留最近2份（TA裁决，防worldbook肥大）
  state.trimAdaptLedger();
  state.saveWorldBook();
  final openCnt = store.fore
      .where((e) => (e['status'] ?? 'open').toString() != 'paid')
      .length;
  log('✓ 弧线$arcNum改编账本已更新（实体${store.ledger.length}，未回收伏笔$openCnt）');
  // v1771：下游快照基于旧改编——只提示不强清（条目可能仍是用户要的）
  final stale = wb.adaptLedger.keys
      .where((k) => (int.tryParse(k) ?? 0) > arcNum)
      .length;
  if (stale > 0) {
    log('⚠ 弧线$arcNum之后有$stale条弧线的改编账本基于旧改编——依次重改编后自动刷新');
  }
  return true;
}

/// v1771：对账输入块——条目全文去掉分镜行（占篇幅大头且实体状态/伏笔
/// 动态都在概述与零件里），超长截断保头保尾。
String buildAdaptLedgerBlock(String content) {
  final lines = <String>[];
  for (final raw in content.split('\n')) {
    final t = raw.trim();
    if (t.isEmpty) continue;
    if (t.startsWith('分镜') || t.startsWith('【分镜')) continue;
    lines.add(raw);
  }
  var out = lines.join('\n');
  const cap = 16000;
  if (out.length > cap) out = '${out.substring(0, cap - 300)}\n……（中略）\n${out.substring(out.length - 300)}';
  return out;
}

/// v1771：改编账本查看弹层（改编页/世界书页共用）——最新快照=全库最大弧线号
void showAdaptLedger(BuildContext context, AppState state) {
  final n = state.adaptLedgerLatestNum();
  final snap = state.adaptLedgerLatest();
  if (n == 0 || snap == null) {
    showDialog(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('📒 改编账本'),
        content: const Text(
          '改编账本为空——改编或续写生成弧线条目后会自动对账建立（记录改编后世界'
          '每个角色/物品/势力的当前状态，以及种下未回收的伏笔）。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('知道了'),
          ),
        ],
      ),
    );
    return;
  }
  final es = snap['entities'] ?? const [];
  final fs = (snap['fore'] ?? const [])
      .where((e) => (e['status'] ?? 'open').toString() != 'paid')
      .toList();
  final catOrder = ['角色', '物品', '势力', '地点', '其他'];
  final sorted = [...es]..sort((a, b) {
    final ia = catOrder.indexOf((a['category'] ?? '其他').toString());
    final ib = catOrder.indexOf((b['category'] ?? '其他').toString());
    return (ia < 0 ? 99 : ia).compareTo(ib < 0 ? 99 : ib);
  });
  String text() {
    final sb = StringBuffer();
    sb.writeln('改编账本（截至弧线$n）：');
    for (final e in sorted) {
      sb.writeln('${e['category'] ?? '其他'}｜${e['name'] ?? ''}｜${e['state'] ?? ''}｜更新于弧线${e['lastArc'] ?? ''}');
    }
    if (fs.isNotEmpty) {
      sb.writeln('【未回收伏笔】');
      for (final f in fs) {
        sb.writeln('${f['content'] ?? ''}（${f['plantedAt'] ?? ''}种下）');
      }
    }
    return sb.toString().trim();
  }

  showModalBottomSheet(
    context: context,
    isScrollControlled: true,
    builder: (_) => DraggableScrollableSheet(
      initialChildSize: 0.7,
      maxChildSize: 0.92,
      minChildSize: 0.4,
      expand: false,
      // v1774：弹层字号A-/A+（TA 11:40；ContentFont 'ledger'键，与分析侧账本共用）
      builder: (ctx, scrollCtrl) => SheetFontScale(
        pageKey: 'ledger',
        builder: (ctx2, fsc, setFs) => Container(
        decoration: BoxDecoration(
          color: Theme.of(ctx).colorScheme.surface,
          borderRadius: const BorderRadius.vertical(top: Radius.circular(16)),
        ),
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      '📒 改编账本（截至弧线$n·${es.length}实体·${fs.length}未回收伏笔）',
                      style: const TextStyle(fontSize: 15, fontWeight: FontWeight.bold),
                    ),
                  ),
                  ContentFontButtons(pageKey: 'ledger', scale: fsc, onChanged: setFs),
                  const SizedBox(width: 6),
                  MiniButton(
                    label: '复制',
                    onTap: () {
                      Clipboard.setData(ClipboardData(text: text()));
                      ScaffoldMessenger.of(ctx).showSnackBar(
                        const SnackBar(content: Text('改编账本全文已复制')),
                      );
                    },
                  ),
                  const SizedBox(width: 6),
                  MiniButton(
                    label: '关闭',
                    onTap: () => Navigator.pop(ctx),
                  ),
                ],
              ),
            ),
            Expanded(
              // v1682：滚动在外选择在内（SelectionArea包滚动=选字手势劫持拖动）
              child: SheetFontScale.scaled(ctx2, fsc, ListView(
                controller: scrollCtrl,
                padding: const EdgeInsets.fromLTRB(12, 4, 12, 24),
                children: [
                  SelectionArea(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        for (final e in sorted)
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 3),
                            child: Text(
                              '${e['category'] ?? '其他'}｜${e['name'] ?? ''}｜${e['state'] ?? ''}｜更新于弧线${e['lastArc'] ?? ''}',
                              style: TextStyle(
                                fontSize: 12,
                                height: 1.5,
                                color: V469Style.textMain,
                              ),
                            ),
                          ),
                        if (fs.isNotEmpty) ...[
                          const SizedBox(height: 10),
                          Text(
                            '🌱 未回收伏笔',
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w700,
                              color: V469Style.accent,
                            ),
                          ),
                          for (final f in fs)
                            Padding(
                              padding: const EdgeInsets.symmetric(vertical: 3),
                              child: Text(
                                '${f['content'] ?? ''}（${f['plantedAt'] ?? ''}种下）',
                                style: TextStyle(
                                  fontSize: 12,
                                  height: 1.5,
                                  color: V469Style.textSec,
                                ),
                              ),
                            ),
                        ],
                      ],
                    ),
                  ),
                ],
              )),
            ),
          ],
        ),
        ),
      ),
    ),
  );
}
