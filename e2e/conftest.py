"""Pytest lifecycle and failure diagnostics for the process harness.
进程 harness 的 pytest 生命周期与失败诊断。
"""

import pytest
from harness import E2EEnvironment, HarnessError


@pytest.hookimpl(hookwrapper=True)
def pytest_runtest_makereport(item, call):
    """Attach setup/call reports so the fixture can summarize failed processes.
    关联 setup/call 报告，使 fixture 能汇总失败进程日志。
    """

    outcome = yield
    report = outcome.get_result()
    setattr(item, f"report_{report.when}", report)


@pytest.fixture
def process_environment(request):
    """Provide one isolated environment and guarantee diagnostics before disposal.
    提供一个隔离环境，并保证删除前输出诊断。
    """

    environment = E2EEnvironment(node_name=getattr(request, "param", "web"))
    try:
        yield environment
    finally:
        failed = any(
            getattr(request.node, f"report_{phase}", None)
            and getattr(request.node, f"report_{phase}").failed
            for phase in ("setup", "call")
        )
        cleanup_error = None
        try:
            try:
                environment.close()
                environment.assert_no_residual_processes()
            except (HarnessError, OSError) as error:
                cleanup_error = error
            if failed or cleanup_error is not None:
                print(environment.log_summary())
        finally:
            try:
                environment.dispose()
            except (HarnessError, OSError) as error:
                if cleanup_error is None:
                    cleanup_error = error
        if cleanup_error is not None:
            raise cleanup_error
