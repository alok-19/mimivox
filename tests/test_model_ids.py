"""Model ids are defined once, in mimivox.config; every other module imports the constant."""

import ast
from pathlib import Path

from mimivox import config

PACKAGE = Path(config.__file__).parent
MODEL_IDS = {
    config.WHISPER_MODEL,
    config.HAAS_JA_MODEL,
    config.CAT_MODEL_ID,
    config.DEFAULT_NOTES_MODEL_ID,
}


def test_model_ids_are_written_only_in_config():
    found = []
    for path in sorted(PACKAGE.rglob("*.py")):
        if path == Path(config.__file__):
            continue
        for node in ast.walk(ast.parse(path.read_text(encoding="utf-8"))):
            if isinstance(node, ast.Constant) and node.value in MODEL_IDS:
                found.append(f"{path.relative_to(PACKAGE)}:{node.lineno} {node.value}")
    assert not found, "Import the model id constant from mimivox.config instead of: " + ", ".join(
        found
    )
