#!/usr/bin/env python3
"""Validate M1 switch metadata against readiness documentation. 校验 M1 切换元数据与 readiness 文档一致。"""

import re
from pathlib import Path

REPOSITORY = Path(__file__).resolve().parents[1]
RULES_PATH = REPOSITORY / "hub/src/goal/m0_rejection.gleam"
DOCUMENT_PATH = REPOSITORY / "docs/m1-readiness.md"


def require(condition: bool, message: str) -> None:
    if not condition:
        raise RuntimeError(message)


def labeled_value(text: str, label: str, indentation: int) -> str:
    match = re.search(
        rf"^ {{{indentation}}}{re.escape(label)}: \"([^\"]+)\",$",
        text,
        re.MULTILINE,
    )
    require(match is not None, f"missing rule metadata: {label}")
    return match.group(1)


def documented_value(section: str, label: str) -> str:
    match = re.search(rf"^- {re.escape(label)}：`([^`]+)`$", section, re.MULTILINE)
    require(match is not None, f"missing documented value: {label}")
    return match.group(1)


def read_rules() -> list[dict[str, str]]:
    source = RULES_PATH.read_text(encoding="utf-8")
    blocks = re.findall(r"^    Rule\(\n(.*?)^    \),", source, re.MULTILINE | re.DOTALL)
    require(len(blocks) == source.count("    Rule("), "unparsed rejection rule")
    rules = []
    for block in blocks:
        field = labeled_value(block, "field", 6)
        require(
            field == labeled_value(block, "field", 8),
            f"client rejection field differs from switch field: {field}",
        )
        rules.append(
            {
                "字段路径": field,
                "绑定能力": labeled_value(block, "capability", 6),
                "能力前提": labeled_value(block, "m1_prerequisite", 6),
                "错误码": labeled_value(block, "code", 8),
                "错误消息": labeled_value(block, "reason", 8),
            }
        )
    return rules


def read_document() -> list[dict[str, str]]:
    text = DOCUMENT_PATH.read_text(encoding="utf-8")
    markers = list(re.finditer(r"^<!-- m1-switch: ([^>]+) -->$", text, re.MULTILINE))
    sections = []
    for index, marker in enumerate(markers):
        end = markers[index + 1].start() if index + 1 < len(markers) else len(text)
        section = text[marker.end() : end]
        entry = {
            label: documented_value(section, label)
            for label in ("字段路径", "错误码", "错误消息", "绑定能力", "能力前提")
        }
        require(
            marker.group(1) == entry["字段路径"],
            "switch marker differs from field path",
        )
        require(
            "- 代码改动点：" in section,
            f"missing code change checklist: {marker.group(1)}",
        )
        require(
            "- 测试解锁点：" in section,
            f"missing test unlock checklist: {marker.group(1)}",
        )
        sections.append(entry)
    return sections


def main() -> None:
    rules = read_rules()
    documented = read_document()
    rule_fields = [rule["字段路径"] for rule in rules]
    documented_fields = [entry["字段路径"] for entry in documented]
    require(
        len(rule_fields) == len(set(rule_fields)), "duplicate rejection switch field"
    )
    require(
        rule_fields == documented_fields,
        "rejection rules and documented switches differ",
    )
    for rule, entry in zip(rules, documented, strict=True):
        require(rule == entry, f"readiness metadata differs for {rule['字段路径']}")
    print(f"m1 readiness: {len(rules)} switch points consistent")


if __name__ == "__main__":
    main()
