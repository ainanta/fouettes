# fouettes_gleam_ref

Reference executor for Fouettes: speaks the agent-executor stdio frame protocol (Gleam/BEAM).
Fouettes 参考 executor：实现 agent↔executor 的 stdio 帧协议（Gleam/BEAM）。

## Build and run 构建与运行

```sh
gleam export escript
./fouettes_gleam_ref \
  --executor gleam-ref \
  --verbs demo.echo,demo.undo,demo.late \
  --hot-reload-dir /var/lib/fouettes/executor/gleam-ref/plugins
```

The executable writes only protocol frames to stdout. Diagnostics go to stderr. The agent must launch the exported escript directly, without a shell and without `gleam run`.
可执行文件只向 stdout 写协议帧，诊断写 stderr。agent 必须不经过 shell 直接启动导出的 escript，不使用 `gleam run`。

Options 参数：

- `--executor`：稳定 executor 名称，默认 `gleam-ref`。
- `--verbs`：逗号分隔、顺序固定且非空的去重白名单；必须与 agent 启动清单完全一致。
- `--hot-reload-dir`：可选热加载目录。
- `--health-interval-ms` / `--reload-interval-ms`：正整数毫秒周期，默认 500/200。
- `--invoke-delay-ms`：调用前的 0..10000 毫秒延迟，默认 0；在串行 runtime loop 内阻塞当前种类的 action、probe 与补偿，用于确定性慢动作与时序验证。

`demo.echo` 与 `demo.undo` 是内置参考实现，原样返回 opaque `args`。调用已预声明但尚未加载的 verb 返回 `verb_not_registered`，不触发协议错误。

Agent launch example agent 启动清单示例：

```json
[{"name":"gleam-ref","program":"/opt/fouettes/fouettes_gleam_ref","args":["--executor","gleam-ref","--verbs","demo.echo,demo.undo,demo.late","--hot-reload-dir","/var/lib/fouettes/executor/gleam-ref/plugins"],"verbs":["demo.echo","demo.undo","demo.late"]}]
```

## Hot reload ABI 热加载接口

The watcher accepts regular, non-link `.gleam` and `.beam` files directly inside the configured directory. Source compilation invokes the `gleam` executable with literal arguments and no shell; compilation artifacts stay in `.fouettes-build` under that directory. Module loading and replacement happen inside the executor BEAM process.
监听器只接受配置目录直接包含的普通非链接 `.gleam` / `.beam` 文件。源码编译以字面参数、无 shell 调用 `gleam`，编译产物留在目录内 `.fouettes-build`；模块加载与替换在 executor BEAM 进程内完成。

A module exports `verbs/0` and `invoke/5`:
模块导出 `verbs/0` 与 `invoke/5`：

```gleam
pub fn verbs() -> List(#(String, String)) {
  [#("demo.late", "demo.undo")]
}

pub fn invoke(
  _verb: String,
  _target: String,
  args: BitArray,
  _deadline: Int,
  _intent_id: BitArray,
) -> Result(BitArray, #(String, String)) {
  Ok(args)
}
```

`verbs/0` returns `(verb, inverse)` pairs. Reload rules:
`verbs/0` 返回 `(verb, inverse)` 对。重载规则：

- Every verb must already occur in the process allowlist. New verbs require a new module; an existing module cannot change its verb set or any existing inverse.
  每个 verb 必须已在进程白名单中。新 verb 由新模块引入；既有模块不得改变 verb 集合或任何既有 inverse。
- Invocation and reload are serialized. Requests arriving during compilation or validation remain queued. Independent health frames continue through the serialized writer.
  调用与重载串行执行；编译或校验期间到达的请求保持排队。独立健康帧经串行写进程继续上报。
- Compilation, loading, descriptor or registry failure retains the previous implementation. If restoring the previous binary itself fails, the executor reports `unhealthy` for supervisor recovery.
  编译、加载、描述符或注册失败保留旧实现；若旧二进制恢复本身失败，executor 上报 `unhealthy`，交由 supervisor 恢复。
- `.gleam` and `.beam` files with the same module basename are ambiguous and rejected. Removing a file does not unload active code. Names that overlap existing runtime or dependency modules are rejected unless that module was loaded by this watcher.
  同名 `.gleam` 与 `.beam` 存在歧义并拒绝；删除文件不卸载已生效代码。除本监听器已加载的模块外，与运行时或依赖模块重名的候选一律拒绝。
- Applied and rolled-back events are reported in `health.message`; no sixth protocol message is introduced.
  生效与回滚事件通过 `health.message` 上报，不引入第六种协议消息。

The executor stores no business state or journal. Results carry all output; agent restart semantics remain authoritative. The hot-reload directory and `.fouettes-build` must be writable inside the mandatory sandbox, and the Gleam compiler must be installed when source loading is used. Precompiled `.beam` loading does not invoke the compiler.
executor 不保存业务状态或 journal，全部输出经 result 返回，重启语义由 agent 决定。热加载目录及 `.fouettes-build` 必须位于强制沙箱的可写区；使用源码加载时必须安装 Gleam 编译器，加载预编译 `.beam` 不调用编译器。

Protocol and isolation contracts are in `proto/executor-protocol.md` and `docs/adr/0002-executor-sandbox.md`.
协议与隔离契约见 `proto/executor-protocol.md` 和 `docs/adr/0002-executor-sandbox.md`。

## Sample services 示例服务

The closed sample set adds `svc.deploy`, `svc.rollback-deploy`, `svc.stop`, `svc.start`, `svc.healthy` and `db.write`. All three local paths must be configured together and are never accepted from an Intent. The Python helpers provide only real process, loopback HTTP and fixed prepared-statement SQLite primitives; they do not expose SQL or shell execution.
封闭示例集增加上述六个动词。三个本地路径必须同时配置，绝不从 Intent 接收。Python helper 只提供真实进程、回环 HTTP 与固定 prepared statement SQLite 原语，不暴露 SQL 或 shell 执行。

```sh
./fouettes_gleam_ref \
  --executor gleam-sample \
  --verbs svc.deploy,svc.rollback-deploy,svc.stop,svc.start,svc.healthy,db.write \
  --sample-root /var/lib/fouettes/executor/gleam-ref/examples \
  --sample-runtime /opt/fouettes/examples/sample_runtime.py \
  --sample-server /opt/fouettes/examples/web_server.py
```

The root contains versioned `releases/`, an atomic `current` symlink, private runtime state and `db.sqlite3`. `examples/fouettes-sample-web.service` is the systemd template. Register `examples/verbs.json` through `scripts/register-verbs.sh`; the data contract is `docs/adapter-contract.md`.
根目录包含版本化 `releases/`、原子 `current` 符号链接、私有运行状态与 `db.sqlite3`。systemd 模板及注册数据位于 `examples/`，数据合同见 `docs/adapter-contract.md`。

Registration requires `FOUETTES_HUB_DB_PATH`, `FOUETTES_HUB_REVIEWER_CERT_DIR`, `FOUETTES_HUB_TLS_CA_CERT`, `FOUETTES_HUB_TLS_REVOCATIONS` and the server-only `FOUETTES_REVIEWER_PRIVATE_KEY`. The optional first script argument selects another definition file. Repeating the command skips identical rows; a changed existing name is rejected.
注册需要上述 Hub 数据库、reviewer 证书、CA、吊销列表及仅服务端的私钥路径环境变量。脚本首个可选参数选择其他定义文件；重复命令跳过相同记录，同名变更会被拒绝。

## Tests 测试

```sh
gleam test
cargo test -p fouettes-agent supervisor_when_gleam_executor_hot_reloads_preserves_protocol_and_new_verb
just ci
```
