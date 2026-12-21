"""Lean tag configuration for the shared config installer."""
from pathlib import Path

from substrate import paths
from substrate.config_trees import ConfigTree, Flat


def _tag_dir(name, setting):
    def dest(tree):
        override = paths.env_value(setting)
        return tree.data_dir / name if override is None else Path(override)
    return dest


def tag_prompts():
    return ConfigTree("lean-tag-prompts", "tags/prompts", Flat("*.txt"),
                      _tag_dir("tag-prompts", "DEVBOT_TAG_PROMPTS_DIR"),
                      required=("lean.txt",), required_by=("lean-global-cache",))


def tag_setup():
    return ConfigTree("lean-tag-setup", "tags/setup", Flat("*.sh", mode=0o755),
                      _tag_dir("tag-setup", "DEVBOT_TAG_SETUP_DIR"),
                      required=("lean.sh",), required_by=("lean-global-cache",))


def tag_teardown():
    return ConfigTree("lean-tag-teardown", "tags/teardown", Flat("*.sh", mode=0o755),
                      _tag_dir("tag-teardown", "DEVBOT_TAG_TEARDOWN_DIR"),
                      required=("lean.sh",), required_by=("lean-global-cache",))
