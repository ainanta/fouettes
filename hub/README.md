# hub

Fouettes hub: 9P server, goal engine, registry, audit (Gleam/BEAM).
Fouettes hub：9P server、goal engine、registry、audit（Gleam/BEAM）。

## Development 开发

```sh
gleam run    # run the entrypoint 运行入口
gleam test   # run the tests 运行测试
```

`gleam run` requires the four `FOUETTES_HUB_TLS_*` paths and a mode-0700 `config/` directory specified in `docs/fouettes-spec.md`; plaintext startup is not supported. The 9P and Intent listeners use separate loopback ports, configured by `FOUETTES_HUB_9P_PORT` (default 5640) and `FOUETTES_HUB_INTENT_PORT` (default 5641).

`gleam run` 需要 `docs/fouettes-spec.md` 指定的四个 `FOUETTES_HUB_TLS_*` 路径及权限为 0700 的 `config/` 目录；不支持明文启动。9P 与 Intent 使用独立的回环端口，分别由 `FOUETTES_HUB_9P_PORT`（默认 5640）与 `FOUETTES_HUB_INTENT_PORT`（默认 5641）配置。
