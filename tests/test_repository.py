from collections import Counter
import re
import shlex
import tomllib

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
            blocks.append(shlex.split(token.content, comments=True))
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
        text = item.get_text(" ").replace(",", "")
        metrics.append(Counter(re.findall(r"\d+(?:\.\d+)?", text)))
    assert examples and blocks and settings and any(metrics)
    return blocks, examples, settings, metrics


def test_readme_examples_and_measurements_match():
    english = readme("README.md", "README.zh-CN.md", "简体中文", "Resource usage")
    chinese = readme("README.zh-CN.md", "README.md", "English", "资源占用")
    for left, right in zip(english, chinese, strict=True):
        assert left == right


def test_example_configuration_matches_defaults():
    defaults = tomllib.loads((ROOT / "src/default-config.toml").read_text())
    example = tomllib.loads((ROOT / "config.example.toml").read_text())
    for section, options in defaults.items():
        assert options.items() <= example[section].items()
