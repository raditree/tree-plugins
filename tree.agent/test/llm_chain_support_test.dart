import 'package:test/test.dart';

import 'ported_core.dart';

/// 响应链类错误文案判定的门禁。
///
/// 这些判定的后果都是"链的去留"，判错的代价不对称：
/// - **漏判 `unsupported`（该永久停用却只清链）** ⇒ 每两跳重犯一次 400，
///   且被拒那跳回退 chat（明文 reasoning_content，输入约翻倍）。现场就是这种：
///   增量 14 次 / 回退 14 次，一次没成功。
/// - **误判 `not found` 为 `unsupported`** ⇒ 链被永久停用，白丢增量能力（只是费钱，不致错）。
///   所以宁可宽一点：只要点名了 `previous_response_id` 且语气是"做不到"，就算不支持。
void main() {
  group('looksLikeUnsupportedResponseChain', () {
    test('路由级：requires a native Responses target（2026-12-13 现场原文）', () {
      const String message =
          '模型端点返回 HTTP 400：{"type":"error","error":{"type":'
          '"invalid_request_error","message":"previous_response_id: requires a '
          'native Responses target; portable routing requires the full '
          'conversation in input"}}';
      expect(looksLikeUnsupportedResponseChain(message), isTrue);
    });

    test('路由级：portable routing 变体同样识别', () {
      expect(
        looksLikeUnsupportedResponseChain(
          'previous_response_id: portable routing requires full conversation',
        ),
        isTrue,
      );
    });

    test('参数级：unsupported / unknown / not support 仍然识别', () {
      for (final String body in <String>[
        'unsupported parameter: previous_response_id',
        'unknown field previous_response_id',
        'previous_response_id is not supported',
        '不支持 previous_response_id',
      ]) {
        expect(
          looksLikeUnsupportedResponseChain(body),
          isTrue,
          reason: body,
        );
      }
    });

    test('没点名 previous_response_id 的一律不算（别把普通 400 吃进来）', () {
      expect(
        looksLikeUnsupportedResponseChain(
          '模型端点返回 HTTP 400：unsupported parameter: max_output_tokens',
        ),
        isFalse,
      );
      expect(
        looksLikeUnsupportedResponseChain(
          '模型端点返回 HTTP 503：upstream unavailable',
        ),
        isFalse,
      );
    });

    test('普通的链失效文案不算"不支持"（它只该清链重试一次）', () {
      expect(
        looksLikeUnsupportedResponseChain(
          'Previous response with id resp_x not found.',
        ),
        isFalse,
      );
    });
  });

  group('looksLikePreviousResponseNotFound', () {
    test('过期 / 不存在：清链重试即可', () {
      for (final String body in <String>[
        'previous_response_not_found',
        "Previous response with id 'resp_1' not found.",
        'previous_response_id: resp_1 does not exist',
        '响应不存在',
      ]) {
        expect(looksLikePreviousResponseNotFound(body), isTrue, reason: body);
      }
    });

    test('普通故障不算链失效', () {
      expect(
        looksLikePreviousResponseNotFound('模型端点返回 HTTP 503'),
        isFalse,
      );
    });

    test('两类判定的关系：不支持也算"失效"（否则会话根本进不到 disable 分支）', () {
      const String message =
          'previous_response_id: requires a native Responses target';
      expect(looksLikePreviousResponseNotFound(message), isTrue);
      expect(looksLikeUnsupportedResponseChain(message), isTrue);
    });
  });

  group('looksLikeContextOverflow', () {
    test('明确超限信号才认', () {
      for (final String body in <String>[
        'maximum context length is 128000 tokens',
        'exceeds the available context size',
        'prompt is too long',
        '上下文超长',
      ]) {
        expect(looksLikeContextOverflow(body), isTrue, reason: body);
      }
    });

    test('参数非法不被当成超限（那会白压一次还多打一次请求）', () {
      expect(
        looksLikeContextOverflow('unsupported parameter: temperature'),
        isFalse,
      );
    });
  });
}
