import json
import logging
import shutil
from pathlib import Path

from .models import SQMConfig, SQMConfigUpdate

logger = logging.getLogger(__name__)

CONFIG_FILENAME = "sqm_config.json"
BACKUP_FILENAME = "sqm_config.json.prev"
CORRUPT_FILENAME = "sqm_config.json.bak"


class ConfigManager:
    def __init__(self, config_dir: str = "."):
        self._config_dir = Path(config_dir)
        self._config_path = self._config_dir / CONFIG_FILENAME
        self._backup_path = self._config_dir / BACKUP_FILENAME
        self._corrupt_path = self._config_dir / CORRUPT_FILENAME
        self._config: SQMConfig = SQMConfig()
        self._load()

    def _load(self) -> None:
        if not self._config_path.exists() or not self._config_path.is_file():
            if self._config_path.is_dir():
                logger.warning("Config path %s is a directory, removing it", self._config_path)
                try:
                    self._config_path.rmdir()
                except OSError:
                    logger.error("Cannot remove config directory %s (in use), falling back to defaults", self._config_path)
                    self._config_path = self._config_dir / (CONFIG_FILENAME + ".fallback")
                    self._backup_path = self._config_dir / (BACKUP_FILENAME + ".fallback")
                    self._corrupt_path = self._config_dir / (CORRUPT_FILENAME + ".fallback")
            logger.info("No config file found, using defaults")
            self._save(self._config)
            return

        try:
            raw = self._config_path.read_text(encoding="utf-8")
            data = json.loads(raw)
            self._config = SQMConfig(**data)
            logger.info("Config loaded from %s", self._config_path)
        except json.JSONDecodeError as exc:
            logger.error("Config file corrupt (JSON error): %s", exc)
            self._handle_corrupt()
        except Exception as exc:
            logger.error("Config file invalid (schema error): %s", exc)
            self._handle_corrupt()

    def _handle_corrupt(self) -> None:
        if self._config_path.is_file():
            try:
                dest = self._corrupt_path
                if dest.exists() and dest.is_file():
                    dest.unlink()
                shutil.move(str(self._config_path), str(dest))
                logger.warning("Corrupt config moved to %s", dest)
            except Exception as exc:
                logger.error("Cannot move corrupt config: %s", exc)
                try:
                    self._config_path.unlink()
                except Exception:
                    pass
        self._config = SQMConfig()
        self._save(self._config)
        logger.info("Reset to default config")

    def _save(self, config: SQMConfig) -> None:
        self._config_dir.mkdir(parents=True, exist_ok=True)
        tmp_path = self._config_path.with_suffix(".tmp")
        try:
            tmp_path.write_text(
                config.model_dump_json(indent=2) + "\n", encoding="utf-8"
            )
            tmp_path.replace(self._config_path)
        except Exception:
            if tmp_path.exists():
                tmp_path.unlink()
            raise

    def get(self) -> SQMConfig:
        return self._config.model_copy()

    def update(self, patch: SQMConfigUpdate) -> SQMConfig:
        current = self._config.model_dump()
        update_data = patch.model_dump(exclude_unset=True)

        for key, value in update_data.items():
            if value is not None:
                current[key] = value

        new_config = SQMConfig(**current)

        if (
            new_config.wan_interface
            and new_config.lan_interface
            and new_config.wan_interface == new_config.lan_interface
        ):
            raise ValueError("WAN and LAN interfaces must be different")

        if self._config_path.is_file():
            try:
                shutil.copy2(str(self._config_path), str(self._backup_path))
            except Exception as exc:
                logger.warning("Failed to create config backup: %s", exc)

        self._config = new_config
        self._save(self._config)
        logger.info("Config updated and saved")
        return self._config.model_copy()

    def set_enabled(self, enabled: bool) -> SQMConfig:
        self._config.sqm_enabled = enabled
        if self._config_path.is_file():
            try:
                shutil.copy2(str(self._config_path), str(self._backup_path))
            except Exception as exc:
                logger.warning("Failed to create config backup: %s", exc)
        self._save(self._config)
        return self._config.model_copy()

    def reload(self) -> SQMConfig:
        self._load()
        return self._config.model_copy()
