# ADR-0002: Executor MVP 沙箱：受控 helper、cgroup v2 与只读挂载视图

- 状态：已接受
- 日期：2026-11-15
- 决策人：nighthecate

## 背景

Executor 必须以独立低权限身份运行并受资源限制，但普通 Agent 自身也必须保持非 root。非 root 进程不能直接切换到另一个 UID，也不能在未经委托时管理 cgroup。仅依赖目录属主和权限位无法阻止 Executor 写入 `/tmp` 等全局可写目录，因此不能完整满足“仅工作目录与 quarantine 可写”的约束。

## 决策

采用以下组合，任何准备失败都拒绝启动 Executor，不存在关闭沙箱的配置：

1. 普通 Agent 以 `fouettes-agent` 系统用户运行并拒绝有效 UID 0；Executor 固定以 `fouettes-exec` 运行。安装脚本创建两个无登录 shell 的系统账号、独立目录及 root 所有的二进制。
2. 同一 root 所有二进制暴露固定 `--sandbox-helper` 与 `--sandbox-cleanup` 入口。sudoers 只允许 `fouettes-agent` 以非交互方式执行这两个入口；启动 helper 不接受任意 UID、服务管理命令或 shell 命令，只接收规范化目录、资源值和 Executor 的 literal program/args。它清除附加组，依次 setgid/setuid，并设置 `no_new_privs` 后 exec。清理 helper 仅接受编码后的 Executor 名称与 cgroup 根，写入 `cgroup.kill` 并等待清空；失败与正常关闭均清理整个 cgroup，防止后代逃逸或阻断重启。正常退出显式关闭 worker 并等待异步清理；worker 被异常中止时由子进程 guard 调用同一固定 helper 做同步最后兜底。清理失败进入 `sandbox_cleanup_failed` 与既有重启预算路径，不按正常停止处理。
3. 每 Executor 使用由名称十六进制编码得到的独立 cgroup v2，写入 `cpu.max`、`memory.max`、`memory.oom.group=1` 和 `pids.max`。Agent 比较进程生命周期前后的 `memory.events.oom_kill` 计数，记录 `agent.executor.oom_killed` 并上报封闭事件 `oom_killed`。OOM 与清理失败同时发生时仍保留该事件，但终态必须是 `sandbox_cleanup_failed`，避免未清空 cgroup 按普通 OOM 失败处理。
4. helper 建立私有 mount namespace，通过 `mount_setattr(AT_RECURSIVE)` 将现有视图递归设为只读，再仅将本 Executor 的工作目录和 quarantine 区域 bind 为可写。这样保留系统库与证书等只读访问，同时拒绝 `/tmp` 和其他路径写入。Executor 可写区是 `quarantine/<executor-component>`；Agent 快照树固定为独立的 `quarantine/snapshots/`，目录为 `0700`，不进入 Executor 的可写 bind。
5. 生产 supervisor 只构造上述 helper 启动命令。测试专用直启 launcher 仅在 `cfg(test)` 中编译，用于隔离验证既有帧协议和重启逻辑，不形成部署开关。
6. seccomp 与 Landlock 不在本决策中实现；后续扩展必须叠加在现有强制沙箱上，不能替代 UID/cgroup/挂载约束。

## 后果

- 正面：普通 Agent 不持 root；helper 是固定入口且最终身份不可回切；资源超限和越权写可由内核强制执行，OOM 可观测并上报；无需把 Executor 动态依赖复制进 chroot。
- 负面：需要 Linux cgroup v2（含 `cgroup.kill`）、支持递归 `mount_setattr` 的内核、sudo 与受控安装；helper 的每次启动需要一次权限代理调用。挂载视图只限制写入，不提供网络或系统调用过滤。
- 运维：安装后必须配置证书与 Executor 清单。普通质量门保留全部非特权测试；`just test-sandbox` 编译测试后仅以 root 执行测试二进制，真实验证降权、OOM、文件系统边界、后代清理及生产 supervisor 的错误码与事件上报。未安装 helper 的环境明确跳过 Agent 进程级 E2E。
- 回滚：撤销源代码提交可恢复协议与逻辑，但已创建账号、sudoers 和 service 需按安装路径单独清理；回滚不得通过保留一个“关闭沙箱”选项实现。

## 参考

- `docs/fouettes-spec.md` §5.4
- `scripts/install-agent.sh`、`scripts/fouettes-agent.sudoers`、`scripts/fouettes-agent.service`
- Linux `cgroup(7)`、`mount_setattr(2)`、`mount_namespaces(7)` 手册
