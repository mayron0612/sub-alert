"""
Reddit keyword alert service.

Runs as a small always-on service:
  * HTTP API   — each iOS device registers its token and syncs its own
                 subreddit/keyword list here.
  * Poll loop  — checks new posts for each active subreddit, matches keywords,
                 and sends APNs pushes to all matching devices.

Storage:
  data.db       SQLite database (devices, subreddits, poll state, stats)
  apns.json     APNs credentials (key_id, team_id, bundle_id, key_file)
  version.json  Current published build number
"""
from __future__ import annotations

import asyncio
import json
import logging
import re
import time
from contextlib import asynccontextmanager, contextmanager
from logging.handlers import RotatingFileHandler
from pathlib import Path

import os

import pyotp
import httpx
from fastapi import Depends, FastAPI, Form, Header, HTTPException
from fastapi.responses import FileResponse, RedirectResponse
from starlette.middleware.sessions import SessionMiddleware
from starlette.requests import Request
from pydantic import BaseModel
from sqlalchemy import Column, Float, Integer, String, Text, create_engine, event
from sqlalchemy.orm import DeclarativeBase, Session, sessionmaker

from apns import APNsClient

# ---------------------------------------------------------------------------
# Paths & constants
# ---------------------------------------------------------------------------
BASE = Path(__file__).resolve().parent
DB_FILE = BASE / "data.db"
APNS_CONFIG = BASE / "apns.json"
VERSION_FILE = BASE / "version.json"
LOG_FILE = BASE / "service.log"

# Legacy JSON files — only read during one-time migration, never written again.
_LEGACY_DEVICES = BASE / "devices.json"
_LEGACY_STATE = BASE / "state.json"
_LEGACY_STATS = BASE / "stats.json"

TICK = 5
REDDIT_LIMIT = 25
SEEN_CAP = 200
PORT = 8787
USER_AGENT = "RedditKeywordAlert/1.0 (personal use)"
API_KEY        = os.environ["API_KEY"]
SESSION_SECRET = os.environ["SESSION_SECRET"]
DASHBOARD_USER = os.environ.get("DASHBOARD_USER", "admin")
DASHBOARD_PASS = os.environ["DASHBOARD_PASS"]
TOTP_SECRET    = os.environ["TOTP_SECRET"]


def require_api_key(x_api_key: str = Header(..., alias="X-Api-Key")):
    if x_api_key != API_KEY:
        raise HTTPException(status_code=403, detail="Forbidden")


def _authenticated(request: Request) -> bool:
    return request.session.get("authenticated", False)

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s %(levelname)s %(name)s: %(message)s",
    handlers=[RotatingFileHandler(LOG_FILE, maxBytes=5_000_000, backupCount=3)],
)
logging.getLogger("httpx").setLevel(logging.WARNING)
log = logging.getLogger("reddit-alert")

# ---------------------------------------------------------------------------
# Database — SQLAlchemy setup
# ---------------------------------------------------------------------------
engine = create_engine(
    f"sqlite:///{DB_FILE}",
    connect_args={"check_same_thread": False},
)
SessionLocal = sessionmaker(bind=engine, autoflush=False, autocommit=False)


@event.listens_for(engine, "connect")
def _set_pragmas(conn, _):
    conn.execute("PRAGMA journal_mode=WAL")
    conn.execute("PRAGMA foreign_keys=ON")


class Base(DeclarativeBase):
    pass


class DBDevice(Base):
    __tablename__ = "devices"
    token = Column(String, primary_key=True)
    environment = Column(String, nullable=False, default="production")
    name = Column(String, nullable=False, default="")
    model = Column(String, nullable=False, default="")
    os_version = Column(String, nullable=False, default="")


class DBSubreddit(Base):
    __tablename__ = "subreddits"
    id = Column(Integer, primary_key=True, autoincrement=True)
    device_token = Column(String, nullable=False, index=True)
    name = Column(String, nullable=False)
    keywords = Column(Text, nullable=False, default="[]")          # JSON array
    exclude_keywords = Column(Text, nullable=False, default="[]")  # JSON array
    active = Column(Integer, nullable=False, default=1)            # 0/1 bool
    refresh_interval = Column(Integer, nullable=False, default=60)


class DBPollState(Base):
    __tablename__ = "poll_state"
    subreddit = Column(String, primary_key=True)
    last_polled = Column(Float, nullable=False, default=0.0)
    seen = Column(Text, nullable=False, default="[]")  # JSON array of post IDs


class DBStat(Base):
    __tablename__ = "stats"
    key = Column(String, primary_key=True)   # "total" | "sub:<name>" | "dev:<token>"
    count = Column(Integer, nullable=False, default=0)


@contextmanager
def get_db():
    db: Session = SessionLocal()
    try:
        yield db
        db.commit()
    except Exception:
        db.rollback()
        raise
    finally:
        db.close()


def _init_db() -> None:
    Base.metadata.create_all(engine)


# ---------------------------------------------------------------------------
# Migration — runs once on first start if the DB is empty
# ---------------------------------------------------------------------------
def _load_legacy_json(path: Path, default):
    try:
        return json.loads(path.read_text())
    except (FileNotFoundError, json.JSONDecodeError):
        return default


def _migrate_from_json() -> None:
    with get_db() as db:
        if db.query(DBDevice).count() > 0:
            return  # Already migrated

        devices_data = _load_legacy_json(_LEGACY_DEVICES, [])
        if isinstance(devices_data, dict):
            # Very old single-device config format
            devices_data = [devices_data] if devices_data.get("device_token") else []

        migrated = 0
        for d in devices_data:
            token = d.get("token") or d.get("device_token", "")
            if not token:
                continue
            db.add(DBDevice(
                token=token,
                environment=d.get("environment") or d.get("apns_environment", "production"),
                name=d.get("name", ""),
                model=d.get("model", ""),
                os_version=d.get("os_version", ""),
            ))
            for s in d.get("subreddits", []):
                db.add(DBSubreddit(
                    device_token=token,
                    name=s.get("name", ""),
                    keywords=json.dumps(s.get("keywords", [])),
                    exclude_keywords=json.dumps(s.get("exclude_keywords", [])),
                    active=1 if s.get("active", True) else 0,
                    refresh_interval=s.get("refresh_interval", 60),
                ))
            migrated += 1

        state_data = _load_legacy_json(_LEGACY_STATE, {})
        for sub_name, entry in state_data.items():
            if isinstance(entry, list):
                seen, last_polled = entry, 0.0
            elif isinstance(entry, dict):
                seen = entry.get("seen", [])
                last_polled = entry.get("last_polled", 0.0)
            else:
                continue
            db.add(DBPollState(
                subreddit=sub_name,
                last_polled=last_polled,
                seen=json.dumps(seen[:SEEN_CAP]),
            ))

        stats_data = _load_legacy_json(_LEGACY_STATS, {})
        total = stats_data.get("total", 0)
        if total:
            db.add(DBStat(key="total", count=total))
        for sub_name, count in stats_data.get("by_subreddit", {}).items():
            db.add(DBStat(key=f"sub:{sub_name}", count=count))
        for token, count in stats_data.get("by_device", {}).items():
            db.add(DBStat(key=f"dev:{token}", count=count))

        if migrated:
            log.info("Migrated %d device(s) from JSON files → SQLite.", migrated)
        else:
            log.info("Fresh database — no JSON data to migrate.")


# ---------------------------------------------------------------------------
# Pydantic models (API layer — unchanged from before)
# ---------------------------------------------------------------------------
class SubredditCfg(BaseModel):
    name: str
    keywords: list[str] = []
    exclude_keywords: list[str] = []
    active: bool = True
    refresh_interval: int = 60


class Device(BaseModel):
    token: str
    environment: str = "production"
    name: str = ""
    model: str = ""
    os_version: str = ""
    subreddits: list[SubredditCfg] = []


class DeviceToken(BaseModel):
    device_token: str
    apns_environment: str | None = None
    name: str | None = None
    model: str | None = None
    os_version: str | None = None


class SubredditList(BaseModel):
    device_token: str
    subreddits: list[SubredditCfg]


# ---------------------------------------------------------------------------
# Device CRUD
# ---------------------------------------------------------------------------
def _row_to_device(db: Session, row: DBDevice) -> Device:
    subs = db.query(DBSubreddit).filter(DBSubreddit.device_token == row.token).all()
    return Device(
        token=row.token,
        environment=row.environment,
        name=row.name,
        model=row.model,
        os_version=row.os_version,
        subreddits=[
            SubredditCfg(
                name=s.name,
                keywords=json.loads(s.keywords),
                exclude_keywords=json.loads(s.exclude_keywords),
                active=bool(s.active),
                refresh_interval=s.refresh_interval,
            )
            for s in subs
        ],
    )


def load_devices() -> list[Device]:
    with get_db() as db:
        rows = db.query(DBDevice).all()
        return [_row_to_device(db, r) for r in rows]


def upsert_device(token: str, **kwargs) -> Device:
    with get_db() as db:
        row = db.get(DBDevice, token)
        if row is None:
            row = DBDevice(token=token)
            db.add(row)

        for key, value in kwargs.items():
            if key == "subreddits":
                continue  # handled separately below
            setattr(row, key, value)

        if "subreddits" in kwargs:
            db.query(DBSubreddit).filter(DBSubreddit.device_token == token).delete()
            for s in kwargs["subreddits"]:
                db.add(DBSubreddit(
                    device_token=token,
                    name=s.name,
                    keywords=json.dumps(s.keywords),
                    exclude_keywords=json.dumps(s.exclude_keywords),
                    active=1 if s.active else 0,
                    refresh_interval=s.refresh_interval,
                ))

        db.flush()
        return _row_to_device(db, row)


# ---------------------------------------------------------------------------
# Poll state CRUD
# ---------------------------------------------------------------------------
def get_poll_entry(db: Session, sub_name: str) -> dict | None:
    row = db.get(DBPollState, sub_name)
    if row is None:
        return None
    return {"seen": json.loads(row.seen), "last_polled": row.last_polled}


def save_poll_entry(db: Session, sub_name: str, seen: list[str], last_polled: float) -> None:
    row = db.get(DBPollState, sub_name)
    if row is None:
        row = DBPollState(subreddit=sub_name)
        db.add(row)
    row.seen = json.dumps(seen[:SEEN_CAP])
    row.last_polled = last_polled


# ---------------------------------------------------------------------------
# Stats CRUD
# ---------------------------------------------------------------------------
def _increment_stats(db: Session, sub: str, token: str) -> None:
    for key in ("total", f"sub:{sub}", f"dev:{token}"):
        row = db.get(DBStat, key)
        if row is None:
            db.add(DBStat(key=key, count=1))
        else:
            row.count += 1


def _read_stats() -> dict:
    total = 0
    by_sub: dict[str, int] = {}
    by_dev: dict[str, int] = {}
    with get_db() as db:
        for r in db.query(DBStat).all():
            if r.key == "total":
                total = r.count
            elif r.key.startswith("sub:"):
                by_sub[r.key[4:]] = r.count
            elif r.key.startswith("dev:"):
                by_dev[r.key[4:]] = r.count
    return {"total": total, "by_subreddit": by_sub, "by_device": by_dev}


# ---------------------------------------------------------------------------
# APNs client (cached per environment)
# ---------------------------------------------------------------------------
_apns_cache: dict[str, APNsClient] = {}


def build_apns(environment: str) -> APNsClient:
    if environment not in _apns_cache:
        try:
            cfg = json.loads((BASE / "apns.json").read_text())
        except (FileNotFoundError, json.JSONDecodeError) as e:
            raise RuntimeError(f"Cannot load apns.json: {e}") from e
        key_file = (BASE / cfg["key_file"]).resolve()
        _apns_cache[environment] = APNsClient(
            key_path=str(key_file),
            key_id=cfg["key_id"],
            team_id=cfg["team_id"],
            bundle_id=cfg["bundle_id"],
            environment=environment,
        )
    return _apns_cache[environment]


# ---------------------------------------------------------------------------
# Reddit polling
# ---------------------------------------------------------------------------
async def fetch_new_posts(client: httpx.AsyncClient, sub: str) -> list[dict]:
    url = f"https://www.reddit.com/r/{sub}/new.json?limit={REDDIT_LIMIT}"
    r = await client.get(url, headers={"User-Agent": USER_AGENT}, timeout=15)
    r.raise_for_status()
    return [c["data"] for c in r.json().get("data", {}).get("children", [])]


def _matches(text: str, pattern: str) -> bool:
    parts = pattern.lower().split("*")
    regex = ".*".join(re.escape(p) for p in parts)
    return bool(re.search(regex, text.lower()))


def match_keyword(title: str, keywords: list[str], exclude_keywords: list[str]) -> str | None:
    for ex in exclude_keywords:
        if _matches(title, ex):
            return None
    if not keywords:
        return "(any)"
    for kw in keywords:
        if _matches(title, kw):
            return kw
    return None


async def notify(db: Session, apns: APNsClient, token: str, sub: str, post: dict, keyword: str) -> None:
    title = post.get("title", "(no title)")
    permalink = post.get("permalink", "")
    url = f"https://www.reddit.com{permalink}" if permalink else post.get("url", "")
    body = title if len(title) <= 160 else title[:157] + "..."
    extra = {
        "postID": post.get("id", ""),
        "subreddit": sub,
        "title": title,
        "author": post.get("author", "unknown"),
        "url": url,
        "matchedKeyword": keyword,
    }
    ok, msg = await apns.send(token, f"r/{sub}", body, extra)
    if ok:
        log.info("Notified r/%s [%s]: %s", sub, keyword, title)
        _increment_stats(db, sub, token)
    else:
        log.error("APNs failed for r/%s: %s", sub, msg)


async def poll_due_subreddits() -> None:
    devices = load_devices()
    if not devices:
        return

    sub_map: dict[str, list[tuple[Device, SubredditCfg]]] = {}
    for device in devices:
        if not device.token:
            continue
        for sub in device.subreddits:
            if sub.active:
                sub_map.setdefault(sub.name, []).append((device, sub))

    if not sub_map:
        return

    now = time.time()

    async with httpx.AsyncClient() as client:
        with get_db() as db:
            for sub_name, device_subs in sub_map.items():
                min_interval = min(s.refresh_interval for _, s in device_subs)
                entry = get_poll_entry(db, sub_name)
                first_run = entry is None
                seen: list[str] = entry["seen"] if entry else []
                last_polled: float = entry["last_polled"] if entry else 0.0

                if not first_run and (now - last_polled) < min_interval:
                    continue

                try:
                    posts = await fetch_new_posts(client, sub_name)
                except Exception as e:  # noqa: BLE001
                    log.warning("Fetch failed for r/%s: %s", sub_name, e)
                    save_poll_entry(db, sub_name, seen, now)
                    continue

                new_ids: list[str] = []
                for post in posts:
                    pid = post.get("id")
                    if not pid or pid in seen:
                        continue
                    new_ids.append(pid)
                    if first_run:
                        continue
                    for device, sub_cfg in device_subs:
                        kw = match_keyword(post.get("title", ""), sub_cfg.keywords, sub_cfg.exclude_keywords)
                        if kw:
                            apns = build_apns(device.environment)
                            await notify(db, apns, device.token, sub_name, post, kw)

                save_poll_entry(db, sub_name, (new_ids + seen)[:SEEN_CAP], now)

                if first_run:
                    log.info("Seeded r/%s with %d existing posts.", sub_name, len(new_ids))


async def poll_loop() -> None:
    log.info("Poll loop started — tick %ss.", TICK)
    while True:
        try:
            await poll_due_subreddits()
        except Exception as e:  # noqa: BLE001
            log.exception("Poll cycle crashed: %s", e)
        await asyncio.sleep(TICK)


# ---------------------------------------------------------------------------
# App lifecycle
# ---------------------------------------------------------------------------
@asynccontextmanager
async def lifespan(_: FastAPI):
    _init_db()
    _migrate_from_json()
    task = asyncio.create_task(poll_loop())
    yield
    task.cancel()


app = FastAPI(title="Reddit Keyword Alert", lifespan=lifespan,
              docs_url=None, redoc_url=None, openapi_url=None)
app.add_middleware(SessionMiddleware, secret_key=SESSION_SECRET)


# ---------------------------------------------------------------------------
# HTTP API
# ---------------------------------------------------------------------------
@app.get("/login", include_in_schema=False)
def login_page():
    return FileResponse(BASE / "login.html", media_type="text/html")


@app.post("/login", include_in_schema=False)
async def login(request: Request, username: str = Form(...), password: str = Form(...)):
    if username == DASHBOARD_USER and password == DASHBOARD_PASS:
        request.session["pending_2fa"] = True
        return RedirectResponse("/login/verify", status_code=302)
    return RedirectResponse("/login?error=1", status_code=302)


@app.get("/login/verify", include_in_schema=False)
def verify_page(request: Request):
    if not request.session.get("pending_2fa"):
        return RedirectResponse("/login", status_code=302)
    return FileResponse(BASE / "verify.html", media_type="text/html")


@app.post("/login/verify", include_in_schema=False)
async def verify(request: Request, code: str = Form(...)):
    if not request.session.get("pending_2fa"):
        return RedirectResponse("/login", status_code=302)
    totp = pyotp.TOTP(TOTP_SECRET)
    if totp.verify(code.strip()):
        request.session.pop("pending_2fa", None)
        request.session["authenticated"] = True
        return RedirectResponse("/dashboard", status_code=302)
    return RedirectResponse("/login/verify?error=1", status_code=302)


@app.get("/login/setup", include_in_schema=False)
def totp_setup(request: Request):
    if not _authenticated(request) and not request.session.get("pending_2fa"):
        return RedirectResponse("/login", status_code=302)
    uri = pyotp.TOTP(TOTP_SECRET).provisioning_uri(
        name=DASHBOARD_USER, issuer_name="Reddit Alert Dashboard"
    )
    html = f"""<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8"/>
  <meta name="viewport" content="width=device-width,initial-scale=1.0"/>
  <title>2FA Setup</title>
  <style>
    *{{box-sizing:border-box;margin:0;padding:0}}
    body{{background:#0f0f0f;color:#e0e0e0;font-family:-apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif;min-height:100vh;display:flex;align-items:center;justify-content:center}}
    .card{{background:#1a1a1a;border:1px solid #2a2a2a;border-radius:14px;padding:40px;width:100%;max-width:400px;text-align:center}}
    h1{{font-size:18px;font-weight:600;color:#fff;margin-bottom:8px}}
    p{{font-size:13px;color:#888;margin-bottom:24px;line-height:1.5}}
    canvas{{border-radius:8px;margin-bottom:20px}}
    .secret{{background:#111;border:1px solid #2e2e2e;border-radius:8px;padding:12px 16px;font-family:monospace;font-size:13px;letter-spacing:2px;color:#ccc;word-break:break-all;margin-bottom:20px}}
    a{{display:inline-block;color:#ff4500;font-size:13px;text-decoration:none}}
    a:hover{{text-decoration:underline}}
    label{{font-size:11px;color:#555;text-transform:uppercase;letter-spacing:0.6px;display:block;margin-bottom:8px}}
  </style>
</head>
<body>
  <div class="card">
    <h1>Authenticator Setup</h1>
    <p>Scan this QR code with Google Authenticator,<br>Authy, or any TOTP app.</p>
    <canvas id="qr"></canvas>
    <label>Or enter this key manually</label>
    <div class="secret">{TOTP_SECRET}</div>
    <a href="/dashboard">← Back to Dashboard</a>
  </div>
  <script src="https://cdn.jsdelivr.net/npm/qrcode/build/qrcode.min.js"></script>
  <script>QRCode.toCanvas(document.getElementById('qr'),{json.dumps(uri)},{{width:200,color:{{dark:'#ffffff',light:'#1a1a1a'}}}});</script>
</body>
</html>"""
    from fastapi.responses import HTMLResponse
    return HTMLResponse(html)


@app.get("/logout", include_in_schema=False)
def logout(request: Request):
    request.session.clear()
    return RedirectResponse("/login", status_code=302)


@app.get("/dashboard", include_in_schema=False)
def dashboard(request: Request):
    if not _authenticated(request):
        return RedirectResponse("/login", status_code=302)
    return FileResponse(BASE / "dashboard.html", media_type="text/html")


@app.get("/health")
def health(request: Request):
    if "text/html" in request.headers.get("accept", ""):
        from fastapi.responses import HTMLResponse
        html = """<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8"/>
  <meta name="viewport" content="width=device-width,initial-scale=1.0"/>
  <title>Status</title>
  <style>
    *{box-sizing:border-box;margin:0;padding:0}
    body{background:#0f0f0f;color:#e0e0e0;font-family:-apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif;min-height:100vh;display:flex;align-items:center;justify-content:center}
    .card{background:#1a1a1a;border:1px solid #2a2a2a;border-radius:14px;padding:48px 40px;width:100%;max-width:360px;text-align:center}
    .dot{width:14px;height:14px;background:#22c55e;border-radius:50%;display:inline-block;margin-bottom:20px;box-shadow:0 0 12px #22c55e88}
    h1{font-size:22px;font-weight:600;color:#fff;margin-bottom:8px}
    p{font-size:13px;color:#555}
  </style>
</head>
<body>
  <div class="card">
    <div class="dot"></div>
    <h1>All Systems Online</h1>
    <p id="ts"></p>
  </div>
  <script>
    const d = new Date();
    document.getElementById('ts').textContent = 'Checked ' + d.toLocaleTimeString();
  </script>
</body>
</html>"""
        return HTMLResponse(html)
    return {"status": "ok"}


@app.get("/stats")
def get_stats(request: Request):
    if not _authenticated(request):
        raise HTTPException(status_code=401, detail="Unauthorized")
    return _read_stats()


@app.get("/app-version")
def app_version():
    try:
        return json.loads(VERSION_FILE.read_text())
    except (FileNotFoundError, json.JSONDecodeError):
        return {"version": "1.0", "build": 1}


@app.get("/config")
def read_config(request: Request):
    if not _authenticated(request):
        raise HTTPException(status_code=401, detail="Unauthorized")
    return {"devices": load_devices()}


@app.put("/subreddits", dependencies=[Depends(require_api_key)])
def write_subreddits(body: SubredditList):
    if not body.device_token:
        raise HTTPException(400, "device_token is required")

    # If a subreddit is being re-enabled, wipe its poll state so the next
    # poll reseeds it cleanly — no backlog flood.
    with get_db() as db:
        old_active = {
            r.name: bool(r.active)
            for r in db.query(DBSubreddit)
                       .filter(DBSubreddit.device_token == body.device_token)
                       .all()
        }
        newly_active = {
            s.name for s in body.subreddits
            if s.active and not old_active.get(s.name, True)
        }
        if newly_active:
            db.query(DBPollState).filter(
                DBPollState.subreddit.in_(newly_active)
            ).delete(synchronize_session=False)
            log.info("Reset poll state for re-enabled: %s", ", ".join(newly_active))

    upsert_device(body.device_token, subreddits=body.subreddits)
    log.info("Subreddits updated for %s... — %d entries.", body.device_token[:8], len(body.subreddits))
    return {"status": "ok", "count": len(body.subreddits)}


@app.post("/device-token", dependencies=[Depends(require_api_key)])
def register_token(body: DeviceToken):
    env = body.apns_environment or "production"
    updates: dict = {"environment": env}
    if body.name is not None:
        updates["name"] = body.name
    if body.model is not None:
        updates["model"] = body.model
    if body.os_version is not None:
        updates["os_version"] = body.os_version
    upsert_device(body.device_token, **updates)
    log.info("Device registered (%s): %s...", env, body.device_token[:8])
    return {"status": "ok"}


@app.post("/test-notification", dependencies=[Depends(require_api_key)])
async def test_notification(device_token: str | None = None):
    log.info("Test notification — token: %s",
             (device_token[:8] + "...") if device_token else "None (all devices)")
    devices = load_devices()
    if not devices:
        raise HTTPException(400, "No devices registered.")

    targets = ([d for d in devices if d.token == device_token]
               if device_token else devices)
    if not targets:
        raise HTTPException(404, "Device not found.")

    payload = {
        "postID": f"test-{int(time.time())}",
        "subreddit": "test", "title": "Test Notification",
        "author": "system", "url": "https://www.reddit.com",
        "matchedKeyword": "test",
    }
    failures: list[str] = []
    for device in targets:
        apns = build_apns(device.environment)
        ok, msg = await apns.send(
            device.token, "Test Notification",
            "Your Reddit alert service is working.", payload,
        )
        if not ok:
            log.error("Test notification failed for %s...: %s", device.token[:8], msg)
            failures.append(msg)

    sent = len(targets) - len(failures)
    if failures and sent == 0:
        raise HTTPException(502, f"APNs error: {failures[0]}")
    return {"status": "sent", "count": sent, "failures": len(failures)}


if __name__ == "__main__":
    import uvicorn
    uvicorn.run(app, host="0.0.0.0", port=PORT, log_level="info")
