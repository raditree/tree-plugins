// 数学字母表映射的**完整性**门禁。
//
// 为什么单独一个文件：这张表是"`\mathbb{R}` 能不能出 ℝ"的唯一依据，
// 它的正确性靠"每个字母表 52 个字母全都有字形"保证 ——
// 少一个（尤其 Unicode 有意留空的那批 `ℂℍℕℝℤ` / `ℬℰℱℋℐℒℳℛ` / `ℭℌℑℜℨ`）
// 用户就会在公式里看到方框。
import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/ui/text/latex/latex_ast.dart';
import 'package:tree_ui_default/ui/text/latex/latex_parser.dart';
import 'package:tree_ui_default/ui/text/latex/math_alphabet.dart';

void main() {
  const Map<String, LatexAlphabet> tables = <String, LatexAlphabet>{
    'mathit 斜体': LatexAlphabet.italic,
    'mathcal 花体': LatexAlphabet.script,
    'mathfrak 哥特体': LatexAlphabet.fraktur,
    'mathbb 黑板体': LatexAlphabet.blackboard,
    'mathsf 无衬线': LatexAlphabet.sansSerif,
    'mathtt 等宽': LatexAlphabet.monospace,
  };

  group('每个字母表的 52 个字母都必须有字形', () {
    for (final MapEntry<String, LatexAlphabet> entry in tables.entries) {
      test('${entry.key}：A-Z + a-z 全命中', () {
        final List<String> missing = <String>[];
        for (int c = 0x41; c <= 0x5A; c++) {
          final String ch = String.fromCharCode(c);
          if (mathLetterFor(entry.value, ch) == null) missing.add(ch);
        }
        for (int c = 0x61; c <= 0x7A; c++) {
          final String ch = String.fromCharCode(c);
          if (mathLetterFor(entry.value, ch) == null) missing.add(ch);
        }
        expect(
          missing,
          isEmpty,
          reason: '${entry.key} 缺这些字母的字形：${missing.join(" ")}'
              '（会显示成方框）',
        );
      });
    }
  });

  group('Unicode 有意留空的码位必须被现成字形补齐', () {
    // 这些字母在 U+1D400 区里是**空洞**（Unicode 早年把它们收在
    // Letterlike Symbols 块里），必须走 holes 表，否则就是方框。
    const Map<String, Map<String, String>> holeChecks =
        <String, Map<String, String>>{
      'mathbb': <String, String>{
        'C': 'ℂ',
        'H': 'ℍ',
        'N': 'ℕ',
        'P': 'ℙ',
        'Q': 'ℚ',
        'R': 'ℝ',
        'Z': 'ℤ',
      },
      'mathcal': <String, String>{
        'B': 'ℬ',
        'E': 'ℰ',
        'F': 'ℱ',
        'H': 'ℋ',
        'I': 'ℐ',
        'L': 'ℒ',
        'M': 'ℳ',
        'R': 'ℛ',
        'e': 'ℯ',
        'g': 'ℊ',
        'o': 'ℴ',
      },
      'mathfrak': <String, String>{
        'C': 'ℭ',
        'H': 'ℌ',
        'I': 'ℑ',
        'R': 'ℜ',
        'Z': 'ℨ',
      },
    };

    const Map<String, LatexAlphabet> byName = <String, LatexAlphabet>{
      'mathbb': LatexAlphabet.blackboard,
      'mathcal': LatexAlphabet.script,
      'mathfrak': LatexAlphabet.fraktur,
    };

    for (final MapEntry<String, Map<String, String>> t in holeChecks.entries) {
      test('${t.key} 的空洞字母拿到期望字形', () {
        final LatexAlphabet alphabet = byName[t.key]!;
        t.value.forEach((String letter, String expected) {
          expect(
            mathLetterFor(alphabet, letter),
            expected,
            reason: '$letter 在 ${t.key} 里是 Unicode 空洞，应补成 $expected',
          );
        });
      });
    }
  });

  test('非字母字符一律保留原样（不换成方框）', () {
    for (final LatexAlphabet a in tables.values) {
      for (final String ch in <String>['中', 'α', '≤', '+', '(', ' ']) {
        expect(
          mathLetterFor(a, ch),
          isNull,
          reason: '`$ch` 不是 ASCII 字母数字，不该被换码位',
        );
      }
    }
  });

  test('粗体 / 直立体 / plain 不走码位（靠字重与 fontStyle）', () {
    for (final LatexAlphabet a in <LatexAlphabet>[
      LatexAlphabet.bold,
      LatexAlphabet.roman,
      LatexAlphabet.plain,
    ]) {
      expect(mathLetterFor(a, 'A'), isNull);
      expect(mathLetterFor(a, 'x'), isNull);
    }
  });

  test('数字只在有码位的字母表里换（黑板体 / 无衬线 / 等宽）', () {
    expect(mathLetterFor(LatexAlphabet.blackboard, '0'), '𝟘');
    expect(mathLetterFor(LatexAlphabet.sansSerif, '0'), '𝟢');
    expect(mathLetterFor(LatexAlphabet.monospace, '0'), '𝟶');
    // 斜体 / 花体 / 哥特体没有数字码位（Unicode 就是这么定的）。
    expect(mathLetterFor(LatexAlphabet.italic, '0'), isNull);
    expect(mathLetterFor(LatexAlphabet.script, '0'), isNull);
    expect(mathLetterFor(LatexAlphabet.fraktur, '0'), isNull);
  });

  test(r'\mathfrak / \mathit 解析成对应字母表（不再降级成 plain）', () {
    final LatexNode frak = parseLatex(r'\mathfrak{g}')!;
    expect(frak, isA<LatexStyled>());
    expect((frak as LatexStyled).alphabet, LatexAlphabet.fraktur);

    final LatexNode ital = parseLatex(r'\mathit{x}')!;
    expect(ital, isA<LatexStyled>());
    expect((ital as LatexStyled).alphabet, LatexAlphabet.italic);

    final LatexNode sans = parseLatex(r'\mathsf{A}')!;
    expect((sans as LatexStyled).alphabet, LatexAlphabet.sansSerif);

    final LatexNode mono = parseLatex(r'\mathtt{A}')!;
    expect((mono as LatexStyled).alphabet, LatexAlphabet.monospace);
  });
}
