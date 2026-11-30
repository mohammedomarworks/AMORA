from pathlib import Path

import yaml


def load_config(path):
    with Path(path).open("r", encoding="utf-8") as stream:
        config = yaml.safe_load(stream)
    if config["project"]["phrase"].strip().upper() != "AMORA":
        raise ValueError("This project config must train the AMORA phrase")
    return config
