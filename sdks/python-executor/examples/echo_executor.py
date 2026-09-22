"""Minimal echo/undo executor for supervision integration tests.

用于监管集成测试的最小 echo/undo Executor。
"""

import argparse

from fouettes_executor_sdk import Executor, Invoke, verb


@verb("demo.echo", inverse="demo.undo")
def echo(invocation: Invoke) -> bytes:
    """Summary: returns the invocation's opaque argument bytes unchanged.
    原样返回调用的不透明参数字节。

    Params: all invoke metadata remains available but is not interpreted.
    所有调用元数据保持可用，但不做解释。
    Returns: the original argument CBOR bytes. 返回原始参数 CBOR 字节。
    Side effects: none. 无副作用。
    """
    return invocation.args


@verb("demo.undo", inverse="demo.echo")
def undo(invocation: Invoke) -> bytes:
    """Summary: returns the compensation payload unchanged for the minimal example.
    最小示例原样返回补偿载荷。

    Params: the inverse relationship is declared as `demo.echo`.
    inverse 关系声明为 `demo.echo`。
    Returns: the original argument CBOR bytes. 返回原始参数 CBOR 字节。
    Side effects: none. 无副作用。
    """
    return invocation.args


def main() -> int:
    """Summary: parses health timing and runs the example over inherited stdio.
    解析健康周期，并通过继承的 stdio 运行示例。

    Returns: the runtime's zero or one process exit status.
    返回运行时的零或一进程退出状态。
    Side effects: consumes stdio until EOF or protocol failure.
    消耗 stdio，直至 EOF 或协议失败。
    """
    parser = argparse.ArgumentParser()
    parser.add_argument("--health-interval-ms", type=int, default=50)
    arguments = parser.parse_args()
    if arguments.health_interval_ms <= 0:
        parser.error("health interval must be positive")
    executor = Executor(
        "python-example",
        "0.1.0",
        [echo, undo],
        health_interval_seconds=arguments.health_interval_ms / 1000,
    )
    return executor.run()


if __name__ == "__main__":
    raise SystemExit(main())
