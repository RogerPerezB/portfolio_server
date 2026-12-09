import hmac
from datetime import datetime, timedelta, timezone
from typing import Optional

from fastapi import APIRouter, Header, HTTPException

from app.core.config import settings
from app.core.database import db
from app.services.garmin_service import garmin_service
from app.services.leetcode_service import leetcode_service

router = APIRouter(tags=["Tasks"])


def _older_than(iso_time: Optional[str], age: timedelta) -> bool:
    if not iso_time:
        return True
    try:
        then = datetime.fromisoformat(iso_time)
    except ValueError:
        return True
    return datetime.now(timezone.utc) - then >= age


@router.post("/refresh")
async def refresh(x_tasks_token: str = Header(default="")):
    """
    Does what the in-process scheduler does, for hosts where the app only runs while it handles
    a request. Cloud Scheduler calls it every 10 minutes, which also keeps an instance warm.
    """
    if not settings.TASKS_TOKEN or not hmac.compare_digest(x_tasks_token, settings.TASKS_TOKEN):
        raise HTTPException(status_code=403, detail="Forbidden")

    # Garmin: same rules as the 30-minute job (asleep before 8 AM, stop once today's score is in).
    garmin = db.get_garmin()
    today = garmin_service._get_local_now().date().isoformat()
    poll_every = timedelta(minutes=settings.GARMIN_POLL_INTERVAL_MINUTES)
    recently_checked = (
        garmin.get("date") == today
        and garmin.get("status") == "no_score_yet"
        and not _older_than(garmin.get("last_updated"), poll_every)
    )
    if not recently_checked:
        await garmin_service.scheduled_poll_job()

    # LeetCode: refresh when the last fetch is older than the poll interval.
    leetcode = db.get_leetcode()
    if _older_than(leetcode.get("last_updated"), timedelta(hours=settings.LEETCODE_POLL_INTERVAL_HOURS)):
        await leetcode_service.fetch_latest_submission()

    return {
        "garmin": db.get_garmin().get("status"),
        "leetcode": db.get_leetcode().get("status"),
    }
