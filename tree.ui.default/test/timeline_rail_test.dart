import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tree_ui_default/ui/app_theme.dart';
import 'package:tree_ui_default/ui/metrics/row_metrics.dart';
import 'package:tree_ui_default/ui/rail_style_service.dart';
import 'package:tree_ui_default/ui/widgets/timeline_row.dart';

/// 时间线结构线（连接轨 / 分级线）的口径，锁在同一个测试里：
///
/// 1. **两根线两个宽度**：连接轨 [TimelineSpine] 读 [RowStyle.spineWidth]、
///    分级线 [TimelineIndent] 读 [RowStyle.indentWidth]，而它们唯一的真源是
///    「设置 → 外观 → 时间线连接线」里的两个滑杆（[RailStyleService.spineWidth] /
///    [RailStyleService.indentWidth]）——用户 2026-12-06：「分级线太粗了，两个改成
///    分开设置」（在这之前是"所有连接轨和分级线用同一个宽度常数"）。
///    分级线出厂更细（1.0）：它离正文更近、又是一整块区域的左边框，同宽显得更粗。
/// 2. **够亮**：取色在深/浅两套主题下与消息区底色的对比度都 ≥ 2.0。这是"结构线
///    看得见、又抢不走正文"的下限（旧的 `outline`@0.85 只有 1.2 上下，等于没画；
///    用户原话「分级线和连接轨太细太暗了」）。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // 消息区底色取主题的 scaffoldBackgroundColor（中栏铺的就是它）
  Color over(Color fg, Color bg) {
    final double a = fg.a;
    return Color.from(
      alpha: 1,
      red: fg.r * a + bg.r * (1 - a),
      green: fg.g * a + bg.g * (1 - a),
      blue: fg.b * a + bg.b * (1 - a),
    );
  }

  double contrast(Color a, Color b) {
    final double la = a.computeLuminance();
    final double lb = b.computeLuminance();
    final double hi = la > lb ? la : lb;
    final double lo = la > lb ? lb : la;
    return (hi + 0.05) / (lo + 0.05);
  }

  /// 把设置恢复出厂，避免测试间互相影响
  void reset() {
    RailStyleService.instance
      ..setSpineWidth(RailStyleService.defaultSpineWidth)
      ..setIndentWidth(RailStyleService.defaultIndentWidth);
  }

  setUp(() => SharedPreferences.setMockInitialValues(<String, Object>{}));
  tearDown(reset);

  test('两根线各有出厂值（连接轨 1.5 / 分级线 1），夹在 1~3 并归到 0.5 步进', () async {
    final RailStyleService service = RailStyleService.instance;
    await service.load();
    expect(service.spineWidth, RailStyleService.defaultSpineWidth);
    expect(service.spineWidth, greaterThan(1), reason: '1px 在高分屏上会被抗锯齿打薄');
    expect(service.indentWidth, RailStyleService.defaultIndentWidth);
    expect(service.indentWidth, 1, reason: '分级线出厂回到细的一档');
    expect(
      service.indentWidth,
      lessThan(service.spineWidth),
      reason: '用户 2026-12-06：分级线比连接轨细',
    );

    // 两根线的夹取互不影响
    service.setSpineWidth(99);
    expect(service.spineWidth, RailStyleService.maxWidth);
    expect(service.indentWidth, 1, reason: '改连接轨不动分级线');
    service.setIndentWidth(0.1);
    expect(service.indentWidth, RailStyleService.minWidth);
    expect(service.spineWidth, RailStyleService.maxWidth, reason: '改分级线不动连接轨');
    service.setSpineWidth(1.4);
    expect(service.spineWidth, 1.5, reason: '归到最近的 0.5 档');
    service.setIndentWidth(1.4);
    expect(service.indentWidth, 1.5, reason: '分级线同样的步进口径');

    // 各存各的键（旧键留下的是连接轨宽度）
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    expect(prefs.getDouble(RailStyleService.spineKey), 1.5);
    expect(prefs.getDouble(RailStyleService.indentKey), 1.5);

    // 重载：认存储里的新值
    service.setSpineWidth(2.5);
    service.setIndentWidth(1);
    await service.load();
    expect(service.spineWidth, 2.5);
    expect(service.indentWidth, 1);
  });

  test('老版本只存过一个宽度：装载时它就是连接轨，分级线取出厂值', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      RailStyleService.spineKey: 2.0,
    });
    final RailStyleService service = RailStyleService.instance;
    await service.load();
    expect(service.spineWidth, 2.0, reason: '沿用旧键，老用户设置不丢');
    expect(service.indentWidth, RailStyleService.defaultIndentWidth);
  });

  testWidgets('连接轨与分级线各用自己的宽度，改一根不动另一根',
      (WidgetTester tester) async {
    // 连接轨拉到最粗、分级线留出厂（1.0）：两者必须各自生效
    RailStyleService.instance
      ..setSpineWidth(3)
      ..setIndentWidth(RailStyleService.defaultIndentWidth);

    late Color railColor;
    late Color borderColor;
    late double borderWidth;
    late double spineWidth;
    late double contentLeft;

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark(const Color(0xFF00FF8C)),
        home: Builder(
          builder: (BuildContext context) {
            railColor = timelineRailColor(context);
            return Scaffold(
              body: Column(
                // 撑满宽度：TimelineIndent 的缩进是**从行左缘起算**的，
                // Column 默认居中会让整块右移、把内容左缘量成几百像素。
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  const TimelineSpine(child: SizedBox(height: 20)),
                  TimelineIndent(child: const Text('组员')),
                ],
              ),
            );
          },
        ),
      ),
    );

    // 分级线：TimelineIndent 的左侧 border
    final Container indent = tester.widget<Container>(
      find
          .descendant(
            of: find.byType(TimelineIndent),
            matching: find.byType(Container),
          )
          .first,
    );
    final BoxBorder? border = (indent.decoration as BoxDecoration?)?.border;
    expect(border, isA<Border>());
    final Border line = border! as Border;
    borderColor = line.left.color;
    borderWidth = line.left.width;
    contentLeft = tester.getTopLeft(find.text('组员')).dx;

    // 连接轨：TimelineSpine 的画笔（宽度是它的公开字段）
    final CustomPaint paint = tester.widget<CustomPaint>(
      find.descendant(
        of: find.byType(TimelineSpine),
        matching: find.byType(CustomPaint),
      ).first,
    );
    spineWidth = (paint.painter! as TimelineSpinePainter).width;

    expect(RowStyle.spineWidth, 3, reason: '连接轨真源是外观设置');
    expect(RowStyle.indentWidth, 1, reason: '分级线是另一档，不被连接轨带着走');
    expect(spineWidth, RowStyle.spineWidth, reason: '连接轨用连接轨的宽度');
    expect(borderWidth, RowStyle.indentWidth, reason: '分级线用分级线的宽度');
    expect(borderColor, railColor, reason: '分级线与连接轨同色（只有粗细分开）');
    expect(
      contentLeft,
      TimelineIndent.contentOffset,
      reason: '线宽变化只影响线本身，内容左缘钉在 contentOffset',
    );

    // 反过来再验一遍：分级线加粗后，内容左缘仍然不动
    RailStyleService.instance.setIndentWidth(3);
    await tester.pumpAndSettle();
    final Container indent2 = tester.widget<Container>(
      find
          .descendant(
            of: find.byType(TimelineIndent),
            matching: find.byType(Container),
          )
          .first,
    );
    expect((indent2.decoration! as BoxDecoration).border, isA<Border>());
    expect(
      ((indent2.decoration! as BoxDecoration).border! as Border).left.width,
      3,
      reason: '分级线跟着自己的滑杆变粗',
    );
    expect(
      tester.getTopLeft(find.text('组员')).dx,
      contentLeft,
      reason: '分级线加粗不挪内容',
    );
  });

  testWidgets('深色主题：连接轨与底色的对比度 ≥ 2，且低于正文', (WidgetTester tester) async {
    await _expectReadable(tester, AppTheme.dark(const Color(0xFF00FF8C)), over, contrast);
  });

  testWidgets('浅色主题：连接轨与底色的对比度 ≥ 2，且低于正文', (WidgetTester tester) async {
    await _expectReadable(tester, AppTheme.light(const Color(0xFF00FF8C)), over, contrast);
  });
}

Future<void> _expectReadable(
  WidgetTester tester,
  ThemeData theme,
  Color Function(Color, Color) over,
  double Function(Color, Color) contrast,
) async {
  late Color rail;
  late Color bg;
  late Color ink;
  await tester.pumpWidget(
    MaterialApp(
      theme: theme,
      home: Builder(
        builder: (BuildContext context) {
          rail = timelineRailColor(context);
          bg = Theme.of(context).scaffoldBackgroundColor;
          ink = Theme.of(context).colorScheme.onSurface;
          return const SizedBox();
        },
      ),
    ),
  );
  final double railContrast = contrast(over(rail, bg), bg);
  expect(
    railContrast,
    greaterThanOrEqualTo(2.0),
    reason: '结构线要读得出来（用户：「太细太暗了」）；实际 $railContrast',
  );
  expect(
    railContrast,
    lessThan(contrast(over(ink, bg), bg)),
    reason: '结构线仍要比正文淡，不能抢字',
  );
}
