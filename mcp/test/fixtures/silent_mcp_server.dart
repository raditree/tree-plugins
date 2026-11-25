// 假 MCP 服务：**永远不回 initialize**，只在 stderr 上留下原因。
//
// 用途：钉住"握手超时的失败原因里必须带上子进程 stderr"——现场 `npx` 起不来 /
// 远端 401 时，子进程的真实报错是唯一能解释超时的东西；早先的实现只留一句
// `TimeoutException after 0:00:20`，排查只能靠手工复现。
import 'dart:io';

void main() {
  stderr.writeln('BOOM: 远端拒绝了 initialize（假 401）');
  // 不读 stdin、不写 stdout：客户端只能等到自己的握手超时。
  sleep(const Duration(seconds: 60));
}
