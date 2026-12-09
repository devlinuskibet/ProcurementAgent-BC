"""Local worker diagnostics shared by the portal and the VS Code terminal watcher.

Business Central stores approval evidence. This log records what the Python process
observed, including failed calls that never created or changed a BC staging entry.
"""
import json
import logging
from copy import deepcopy
from datetime import datetime, timezone
from pathlib import Path

from uvicorn.config import LOGGING_CONFIG

WORKER_DIR = Path(__file__).resolve().parent
ACTIVITY_PATH = WORKER_DIR / "activity.log"
activity_logger = logging.getLogger("sacco.activity")


def start_activity_log():
    """Attach one UTF-8 writer for web requests, background evaluations and recovery threads."""
    handler = logging.FileHandler(ACTIVITY_PATH, encoding="utf-8", delay=True)
    handler.setFormatter(logging.Formatter("%(message)s"))
    activity_logger.setLevel(logging.INFO)
    activity_logger.propagate = False
    activity_logger.addHandler(handler)
    return handler


def record_event(message, *, level="INFO", task=None):
    """Callers supply operational summaries. Documents, model prompts, reply text and credentials stay out of this feed."""
    event = {"time": datetime.now(timezone.utc).isoformat(timespec="milliseconds"),
             "level": level, "message": message}
    if task:
        event.update(task=task["entryNo"], stage=task["stage"])
    activity_logger.log(getattr(logging, level), json.dumps(event, ensure_ascii=False))


def recent_events():
    """Read a bounded tail so polling cost stays fixed as the on-disk history grows."""
    try:
        with ACTIVITY_PATH.open("rb") as stream:
            size = stream.seek(0, 2)
            start = max(0, size - 256 * 1024)
            stream.seek(start)
            if start:
                stream.readline()
            data = stream.read(256 * 1024)
    except FileNotFoundError:
        return []
    result = []
    # A reader can catch a partial final write. The next poll picks it up after its newline arrives.
    for line in data.split(b"\n")[:-1][-200:]:
        try:
            event = json.loads(line)
            if isinstance(event, dict) and all(key in event for key in ("time", "level", "message")):
                result.append(event)
        except (UnicodeError, ValueError):
            continue
    return result


def worker_log_config():
    """Keep Uvicorn console output and append timestamped access/diagnostic logs across local restarts."""
    config = deepcopy(LOGGING_CONFIG)
    config["formatters"]["disk"] = {"format": "%(asctime)s %(levelname)s %(message)s"}
    for name, filename, logger in (("http_file", "worker.log", "uvicorn.access"),
                                   ("diagnostic_file", "worker-error.log", "uvicorn")):
        config["handlers"][name] = {"class": "logging.FileHandler", "filename": str(WORKER_DIR / filename),
                                    "encoding": "utf-8", "formatter": "disk", "delay": True}
        config["loggers"][logger]["handlers"].append(name)
    return config
