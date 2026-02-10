# NOTE: bootstrap skeleton: recipes are placeholders until sub-projects land in later modules.
# 骨架占位：hub/agent/executors 等子项目在后续模块落地后，将各 recipe 替换为真实命令。

build:
    @echo "build: no sub-projects yet (placeholder)"

test:
    @echo "test: no sub-projects yet (placeholder)"

lint:
    @echo "lint: no sub-projects yet (placeholder)"

fmt:
    @echo "fmt: no sub-projects yet (placeholder)"

ci: fmt lint test
    @echo "ci: ok"
