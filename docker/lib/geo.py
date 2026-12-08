"""Auto-detect timezone and locale from proxy exit IP."""

from __future__ import annotations

import json
import os
import re
import shlex
import urllib.request

# Country code → (locale, accept-language)
COUNTRY_LOCALE = {
    "US": ("en_US", "en-US,en;q=0.9"),
    "GB": ("en_GB", "en-GB,en;q=0.9"),
    "CA": ("en_US", "en-US,en;q=0.9"),
    "AU": ("en_AU", "en-AU,en;q=0.9"),
    "JP": ("ja_JP", "ja,en-US;q=0.9,en;q=0.8"),
    "KR": ("ko_KR", "ko,en-US;q=0.9,en;q=0.8"),
    "CN": ("zh_CN", "zh-CN,zh;q=0.9,en;q=0.8"),
    "TW": ("zh_TW", "zh-TW,zh;q=0.9,en;q=0.8"),
    "HK": ("zh_TW", "zh-HK,zh;q=0.9,en;q=0.8"),
    "DE": ("de_DE", "de,en-US;q=0.9,en;q=0.8"),
    "FR": ("fr_FR", "fr,en-US;q=0.9,en;q=0.8"),
    "SG": ("en_US", "en-SG,en;q=0.9"),
}

DEFAULT_LOCALE = "en_US"
DEFAULT_ACCEPT = "en-US,en;q=0.9"
DEFAULT_TIMEZONE = "UTC"
_TZ_RE = re.compile(r"^[A-Za-z0-9_+-]+(?:/[A-Za-z0-9_+-]+)*$")
_CC_RE = re.compile(r"^[A-Z]{2}$")
_ZONEINFO_DIR = "/usr/share/zoneinfo"


def _sanitize_timezone(value: object) -> str:
    tz = str(value or "").strip()
    if not tz or not _TZ_RE.fullmatch(tz) or ".." in tz:
        return DEFAULT_TIMEZONE
    if os.path.isdir(_ZONEINFO_DIR) and not os.path.isfile(os.path.join(_ZONEINFO_DIR, tz)):
        return DEFAULT_TIMEZONE
    return tz


def _sanitize_country_code(value: object) -> str:
    cc = str(value or "").strip().upper()
    return cc if _CC_RE.fullmatch(cc) else ""


def _fetch_json(url: str) -> dict:
    req = urllib.request.Request(url, headers={"User-Agent": "ccimage"})
    with urllib.request.urlopen(req, timeout=10) as resp:
        payload = json.loads(resp.read())
    return payload if isinstance(payload, dict) else {}


def _detect_from_providers() -> tuple[str, str, str, str]:
    providers = [
        "https://ipwho.is/",
        "https://ipapi.co/json/",
    ]
    for url in providers:
        try:
            data = _fetch_json(url)
        except Exception:
            continue
        if url.startswith("https://ipwho.is/"):
            if data.get("success") is not True:
                continue
            tz_info = data.get("timezone")
            tz_id = tz_info.get("id", "") if isinstance(tz_info, dict) else tz_info
            return (
                str(data.get("ip", "")).strip(),
                str(data.get("country", "")).strip(),
                _sanitize_country_code(data.get("country_code", "")),
                _sanitize_timezone(tz_id),
            )
        if url.startswith("https://ipapi.co/"):
            if data.get("error"):
                continue
            cc = _sanitize_country_code(data.get("country_code", ""))
            if not cc:
                continue
            return (
                str(data.get("ip", "")).strip(),
                str(data.get("country_name", "")).strip(),
                cc,
                _sanitize_timezone(data.get("timezone", "")),
            )
    return ("", "", "", "")


def detect() -> dict[str, str]:
    """Query exit IP geolocation over HTTPS, return sanitized timezone/locale/language info.

    Returns dict with keys: timezone, locale, language, accept_language, country, country_code, ip
    """
    ip, country, cc, tz = _detect_from_providers()
    if not cc:
        return {}

    locale, accept = COUNTRY_LOCALE.get(cc, (DEFAULT_LOCALE, DEFAULT_ACCEPT))

    return {
        "ip": ip,
        "country": country,
        "country_code": cc,
        "timezone": tz,
        "locale": locale,
        "language": locale.split("_")[0],
        "accept_language": accept,
    }


def accept_language_for_locale(locale_name: str) -> str:
    base = (locale_name or "").split(".", 1)[0].strip()
    for loc, accept in COUNTRY_LOCALE.values():
        if loc == base:
            return accept
    return DEFAULT_ACCEPT


if __name__ == "__main__":
    import sys

    info = detect()
    if not info:
        print("Failed to detect geolocation", file=sys.stderr)
        sys.exit(1)

    # Output as shell-safe export lines
    print(f"export TZ={shlex.quote(info['timezone'])}")
    print(f"export LANG={shlex.quote(info['locale'] + '.UTF-8')}")
    print(f"export LANGUAGE={shlex.quote(info['language'])}")
    print(f"export LC_ALL={shlex.quote(info['locale'] + '.UTF-8')}")
    print(f"export ACCEPT_LANGUAGE={shlex.quote(info['accept_language'])}")
    print(f"# Detected: {info['ip']} -> {info['country']} ({info['timezone']})", file=sys.stderr)
