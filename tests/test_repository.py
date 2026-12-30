from collections import Counter
from itertools import groupby
import re
import tomllib

from bashlex import state, tokenizer
from bs4 import BeautifulSoup
from markdown_it import MarkdownIt
import pytest

from conftest import ROOT
from scripts.release import release_notes, version


def test_release_notes_match_binary():
    tag = f"v{version()}"
    changelog = (ROOT / "CHANGELOG.md").read_text()
    notes = release_notes(changelog, tag)
    assert notes in changelog
    assert "\n## " not in notes
    with pytest.raises(ValueError):
        release_notes(changelog, tag + ".1")
    with pytest.raises(ValueError):
        release_notes(changelog[:changelog.index(notes)], tag)


def bash_commands(source):
    # Bash 词法分析保留引号和转义，忽略注释和参数之间的空白。
    tokens = tokenizer.tokenizer(source, state.parserstate())
    groups = groupby(tokens, key=lambda token: token.ttype == tokenizer.tokentype.NEWLINE)
    return [tuple(token.value for token in group) for newline, group in groups if not newline]


def session_measurements(table):
    measurements = {}
    for row in table.select("tbody tr"):
        sessions, memory, processes, threads = (cell.get_text(strip=True) for cell in row.select("td"))
        count = int(sessions)
        assert count not in measurements, f"重复的空闲会话数量 {count}"
        measurements[count] = (memory, int(processes), int(threads))
    assert measurements
    return measurements


def readme(filename, other, language, performance):
    source = (ROOT / filename).read_text()
    parser = MarkdownIt().enable("table")
    tokens = parser.parse(source)
    page = BeautifulSoup(parser.renderer.render(tokens, parser.options, {}), "html.parser")
    assert page.find("a", href=other, string=language), filename
    blocks = []
    for token in tokens:
        if token.type != "fence":
            continue
        if token.info == "bash":
            blocks.append(bash_commands(token.content))
        elif token.info == "toml":
            defaults = tomllib.loads(token.content)
            assert defaults == tomllib.loads((ROOT / "src/default-config.toml").read_text())
            blocks.append(defaults)
        else:
            blocks.append((token.info, token.content))
    examples = Counter(code.get_text() for code in page.select("td code"))
    settings = Counter(code.get_text() for code in page.select("strong code"))
    metrics = []
    section = page.find("h2", string=performance)
    assert section is not None, filename
    for item in section.find_next_siblings():
        if item.name == "h2":
            break
        if item.name == "table":
            metrics.append(session_measurements(item))
            continue
        text = item.get_text(" ").replace(",", "")
        metrics.append(Counter(re.findall(r"\d+(?:\.\d+)?", text)))
    assert examples and blocks and settings and any(metrics)
    return blocks, examples, settings, metrics


def test_readme_examples_and_measurements_match():
    english = readme("README.md", "README.zh-CN.md", "简体中文", "Resource usage")
    chinese = readme("README.zh-CN.md", "README.md", "English", "资源占用")
    for left, right in zip(english, chinese, strict=True):
        assert left == right


def test_bash_example_preserves_expansion_and_command_boundaries():
    install = 'IMX_PREFIX="$HOME/apps/imx" bash'
    assert bash_commands(install) != bash_commands("IMX_PREFIX='$HOME/apps/imx' bash")
    assert bash_commands("imx ls\nimx select") != bash_commands("imx ls imx select")
    assert bash_commands('echo "# one"') != bash_commands('echo "# two"')
    assert bash_commands("imx  ls  # list\n\nimx select") == bash_commands("imx ls # 列表\nimx select")


def test_session_measurements_keep_values_and_units_with_their_session_count():
    def measurements(*rows):
        header = "| Sessions | PSS | Processes | Threads |\n| --- | --- | --- | --- |\n"
        html = MarkdownIt().enable("table").render(header + "\n".join(rows))
        return session_measurements(BeautifulSoup(html, "html.parser").table)

    ten = "| 10 | 4.86 MiB | 10 | 10 |"
    hundred = "| 100 | 30.96 MiB | 100 | 100 |"
    expected = measurements(ten, hundred)
    assert measurements(hundred, ten) == expected
    assert measurements("| 10 | 30.96 MiB | 10 | 10 |", "| 100 | 4.86 MiB | 100 | 100 |") != expected
    assert measurements("| 10 | 4.86 MB | 10 | 10 |", hundred) != expected
    with pytest.raises(AssertionError, match="重复的空闲会话数量"):
        measurements(ten, ten)


def test_example_configuration_matches_defaults():
    defaults = tomllib.loads((ROOT / "src/default-config.toml").read_text())
    example = tomllib.loads((ROOT / "config.example.toml").read_text())
    for section, options in defaults.items():
        assert options.items() <= example[section].items()
