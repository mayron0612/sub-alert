"""
APNs push client.

Signs a short-lived ES256 JWT with the .p8 key and sends notifications to
Apple's HTTP/2 push service. The JWT is cached and only regenerated every
~50 minutes — Apple rejects providers that refresh tokens too frequently.

A single persistent HTTP/2 connection is reused across pushes (Apple
recommends this and the connection pool is transparently recreated on error).
"""
from __future__ import annotations

import json
import time

import httpx
import jwt

SANDBOX_HOST = "https://api.sandbox.push.apple.com"
PRODUCTION_HOST = "https://api.push.apple.com"

# Apple allows a provider token to live up to 60 min; refresh well before that.
TOKEN_TTL = 3000  # 50 minutes


class APNsClient:
    def __init__(
        self,
        key_path: str,
        key_id: str,
        team_id: str,
        bundle_id: str,
        environment: str = "sandbox",
    ):
        self.key_id = key_id
        self.team_id = team_id
        self.bundle_id = bundle_id
        self.environment = environment
        with open(key_path, "r") as f:
            self.private_key = f.read()
        self._token: str | None = None
        self._token_time: float = 0.0
        self._http: httpx.AsyncClient | None = None

    @property
    def host(self) -> str:
        return SANDBOX_HOST if self.environment == "sandbox" else PRODUCTION_HOST

    def _jwt(self) -> str:
        now = time.time()
        if self._token and (now - self._token_time) < TOKEN_TTL:
            return self._token
        self._token = jwt.encode(
            {"iss": self.team_id, "iat": int(now)},
            self.private_key,
            algorithm="ES256",
            headers={"kid": self.key_id},
        )
        self._token_time = now
        return self._token

    @property
    def _client(self) -> httpx.AsyncClient:
        if self._http is None:
            self._http = httpx.AsyncClient(http2=True, timeout=10)
        return self._http

    async def send(
        self,
        device_token: str,
        title: str,
        body: str,
        extra: dict | None = None,
    ) -> tuple[bool, str]:
        """Send one notification. Returns (success, message)."""
        payload: dict = {
            "aps": {"alert": {"title": title, "body": body}, "sound": "default"}
        }
        if extra:
            payload.update(extra)

        headers = {
            "authorization": f"bearer {self._jwt()}",
            "apns-topic": self.bundle_id,
            "apns-push-type": "alert",
            "apns-priority": "10",
            "content-type": "application/json",
        }
        url = f"{self.host}/3/device/{device_token}"

        try:
            resp = await self._client.post(
                url, headers=headers, content=json.dumps(payload)
            )
            if resp.status_code == 200:
                return True, "ok"
            return False, f"HTTP {resp.status_code}: {resp.text or '(no body)'}"
        except Exception as e:  # noqa: BLE001
            self._http = None  # Force a fresh connection next send
            return False, f"{type(e).__name__}: {e}"
