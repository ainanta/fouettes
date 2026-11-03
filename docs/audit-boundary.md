# 审计边界与外部锚定

## 1. 可复现范围

审计与 replay 的承诺仅限于**执行面**：意图、规范化参数、执行结果、Hub 与执行节点 journal、Goal 状态迁移、人工批准和补偿链。审计记录模型在当时给出的决策内容，以及系统对该决策实际采取的校验、拒绝、派发和终态。

模型行为本身不按比特复现。即使采样温度固定，浮点运算次序、批处理、并列候选和运行环境差异仍可能改变输出。因此：

- replay 可以根据持久化意图与参数重建一次执行面操作；
- replay 不得宣称同一输入必然产生相同的模型推理、文本或计划；
- 审计中的决策记录是历史证据，不是对未来模型行为的预测；
- 未持久化的瞬时推理过程不属于执行面 replay 契约。

## 2. 账本事实与字段

`audit` 是唯一审计事实源。`/goal/<id>/audit-trail` 每次读取时直接查询该表并编码为确定性 CBOR，不物化第二份副本。审计表只允许追加；数据库触发器拒绝 UPDATE 和 DELETE。

每行保存事件时间、actor 公开密钥指纹、规范 path、事件时的完整 QID 三元组、动作、verb、参数 hash、结果 hash、detail、严重级别和可空 Goal 关联。内部系统动作使用稳定的内部 actor 名称，不伪造人员或节点密钥指纹。

字段适用规则：

| 事件 | verb | args_hash | result_hash |
| --- | --- | --- | --- |
| 动词受理 | 实际动词 | 实际 Intent args | NULL |
| 受理前拒绝 | 可从规范路径确定时填写；否则 NULL | 已形成确定性 CBOR 时填写；否则 NULL | NULL |
| `result` 终态 | 实际动词 | 原 Intent args | 执行节点上报的原始 result CBOR |
| `failure` / `rejected` / `uncertain` | 实际动词 | 原 Intent args | NULL |
| Goal 接受 | NULL | 确定性 manifest CBOR | NULL |
| Goal 完结 | NULL | NULL | 原始 Goal result CBOR |
| 其他 Goal、注册、锁与闸门事件 | 有对应控制动词时填写；否则 NULL | 有对应确定性请求时填写；否则 NULL | 无对应结果时为 NULL |

`detail` 保存确定性的结构化事件详情。拒绝详情使用稳定类别，不复制原始请求参数、机密材料或未经约束的错误负载。相同终态重报保持幂等，不重复追加审计。

## 3. CBOR hash 边界

`args_hash` 与 `result_hash` 固定为 SHA-256 的 32 字节原始 digest；十六进制只用于展示。

- 外部 JSON 先按注册 schema 定型并直接编码为确定性 CBOR，之后才对所得字节求 hash。
- Goal 内部参数、Intent args 和 执行节点 result 使用既有原始 CBOR 字节，不为审计重新编码。
- JSON 文本、键序、空白和等价数字写法不直接进入 hash。
- 拒绝发生在确定性 CBOR 形成之前时，对应 hash 为 NULL，不得改用 JSON 文本 hash 冒充。
- hash 用于标识执行面字节，不替代签名、访问控制或机密保护。

## 4. `prev_hash` 与外部锚定

`prev_hash` 在当前版本只建列并保留 NULL，不构造、验证或宣称存在 hash 链。任何外部锚定证明都不得依赖一个尚未实现的链式承诺。

锚定插件由服务端宿主注入。调用方给出正数、正序的闭 audit id 区间；Hub 从权威表读取非空、按 id 排序的行区间并交给插件。id 连续性不作假设。插件输入不包含可写 Store 句柄，输出包含区间边界、算法标识和证明字节。

默认 null 实现返回 `algorithm = "null"` 与空 payload，明确表示不存在外部锚定证明。区间非法、区间无行、插件改变边界、读取失败和插件失败均显式返回，不隐式重试。插件的传输、调度、持久化和外部信任策略由宿主决定；锚定接口本身不写审计行，也不修改 `prev_hash`。
