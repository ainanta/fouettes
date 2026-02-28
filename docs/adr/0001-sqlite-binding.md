# ADR-0001: Hub SQLite 绑定选型：sqlight（esqlite NIF）

- 状态：已接受
- 日期：2026-11-08
- 决策人：nighthecate

## 背景

Hub（Gleam/BEAM）全部持久状态落 SQLite（WAL），见 `docs/fouettes-spec.md` §3.4。Gleam 语言本身没有 SQLite 能力，必须经 BEAM 生态的 NIF 绑定。约束：

- 不引入 Elixir 工具链（hub 是纯 Gleam/Erlang 工程）；
- 许可证与仓库兼容（Apache-2.0 或更宽松）；
- 支持 WAL、参数绑定、显式事务，且自带 SQLite 编译产物（不强依赖系统 sqlite3 头文件）；
- 维护活跃、API 稳定。

## 决策

采用 **sqlight**（Gleam 原生 API）+ **esqlite**（其底层 Erlang NIF，c_src 内置 SQLite amalgamation 3.50.4）。版本由 `hub/manifest.toml` 锁定：sqlight 1.2.0、esqlite 0.10.0。

## 备选

- **直接 FFI esqlite**：功能等价，但需自维护 Gleam 值↔Erlang 项转换与错误映射，重复 sqlight 已完成的成熟工作，且自写 FFI 面更大。
- **processone sqlite3（hex 包 sqlite3）**：同为纯 Erlang NIF，但许可证 EPL-1.1（弱 copyleft），与仓库策略不一致。
- **exqlite / ecto_sqlite3**：Elixir 生态库，引入整套 Elixir 工具链仅为一条 NIF，成本不成比例。
- **shell 到 sqlite3 CLI**：无连接与事务语义，无法支撑 WAL 与迁移框架，否决。

## 后果

- 正面：Gleam 类型化 API（typed `Value` + `Decoder` 解码行）；NIF 自带 amalgamation，构建只要求 C 工具链，不要求系统 sqlite3；升级跟随 hex 包与 manifest 锁定。
- 负面：NIF 崩溃会拖垮整个 BEAM 节点（缓解：SQLite C 代码成熟度极高；崩溃注入测试覆盖恢复路径）；仅限 Erlang target（hub 本就 BEAM-only，不构成代价）；编译时间增加一次性 C 构建。

## 参考

- `hub/gleam.toml`、`hub/manifest.toml`
- `docs/fouettes-spec.md` §3.4（存储）、§8（审计）
- 上游：<https://github.com/lpil/sqlight>、<https://github.com/mmzeeman/esqlite>
