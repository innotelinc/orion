#!/usr/bin/env python3
"""Create Orion's sign-in in Authentik (runs on the edge host).

One OIDC client, one application. The redirect URI is the oauth2-proxy
callback at the public hostname — the proxy, not the desktop, talks to
Authentik. Idempotent: re-running reuses the provider and only rewrites the
local env file.

    python3 provision-authentik.py
"""

import json
import os
import re
import secrets
import sys
import urllib.error
import urllib.request

CERULEAN_ENV = "/usr/src/projects/complete/1-primary/cerulean/.env"
OUT = os.environ.get("ORION_SSO_ENV", "/root/orion-sso/orion-sso.env")
HOST = "nas.innotel.us"
PROVIDER_NAME = "Orion NAS"
APP_SLUG = "orion"
APP_NAME = "Orion NAS"

# Copied from the estate's existing OIDC providers so the flows and signing key
# are the same ones every other application uses.
AUTHORIZATION_FLOW = "0429749a-74c5-44b0-91b1-a3a81b6751cb"
INVALIDATION_FLOW = "6f3bafe8-7000-4e04-823b-fba1c946642e"
SIGNING_KEY = "1a438dc3-4b6a-4cd1-beb2-de8d56f1edc3"

# Authentik's stock `email` mapping returns `"email_verified": False`, which
# oauth2-proxy refuses: the callback dies with HTTP 500 and the log says the
# id_token's email isn't verified. The estate's own mapping says True, because
# the address comes from this directory and nowhere else. Use it, never the
# default one.
# The app greets people by name, and oauth2-proxy forwards preferred_username
# as X-Auth-Request-Preferred-Username. Authentik's stock mapping points that
# at the handle (`dhunter`), so Orion adds a mapping of its own that carries the
# person's display name instead; the app falls back to the handle when a user
# has no name set. Appended last so its key wins when the claims are merged.
DISPLAY_MAPPING_NAME = "Orion display name"
DISPLAY_MAPPING_EXPRESSION = (
    'return {"preferred_username": request.user.name or request.user.username}'
)
EMAIL_MAPPING = "2f43cd0a-2de6-4443-9ee6-84db4d2a29f3"
DEFAULT_EMAIL_MAPPING = "6c78e0c1-a6b3-4446-b945-26b6adeb2ebc"
MAPPINGS = [
    "9edf050c-3bc1-4dee-b59e-62eee652fdaa",  # openid
    EMAIL_MAPPING,  # email, with email_verified true
    "369b13da-9ef0-4592-b15e-2edf4b7addd2",  # profile
    "90c10b21-babd-4a68-8e55-e8b1caeb8c04",  # groups (Innotel mapping)
]

# Authentik's API defaults this to an EMPTY list when a provider is created
# without it, and an empty list allows no grant at all: every
# response_type=code request is answered with `error=invalid_request` before
# the user even sees a login form, and the proxy turns that into a 403.
GRANT_TYPES = ["authorization_code", "refresh_token"]

env = {}
for line in open(CERULEAN_ENV):
    match = re.match(r"^([A-Za-z_][A-Za-z0-9_]*)=(.*)$", line.rstrip("\n"))
    if match:
        env[match.group(1)] = match.group(2).strip().strip('"').strip("'")

API = env["AUTHENTIK_API_URL"].rstrip("/")
if not API.endswith("/api/v3"):
    API += "/api/v3"
TOKEN = env["AUTHENTIK_BOOTSTRAP_TOKEN"]


def call(path, method="GET", body=None):
    data = json.dumps(body).encode() if body is not None else None
    request = urllib.request.Request(API + path, data=data, method=method)
    request.add_header("Authorization", "Bearer " + TOKEN)
    request.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            raw = response.read().decode()
            return json.loads(raw) if raw.strip() else None
    except urllib.error.HTTPError as error:
        raise SystemExit(
            f"{method} {path} -> HTTP {error.code}: {error.read().decode()[:400]}"
        )


def find_provider():
    for provider in call("/providers/oauth2/?page_size=200")["results"]:
        if provider["name"] == PROVIDER_NAME:
            return provider
    return None


def ensure_display_mapping() -> str:
    """Create (or repair) the scope mapping that carries the display name."""
    for mapping in call("/propertymappings/provider/scope/?page_size=200")["results"]:
        if mapping["name"] != DISPLAY_MAPPING_NAME:
            continue
        if mapping.get("expression") != DISPLAY_MAPPING_EXPRESSION:
            call(
                f"/propertymappings/provider/scope/{mapping['pk']}/",
                "PATCH",
                {"expression": DISPLAY_MAPPING_EXPRESSION},
            )
            print(f"display mapping repaired: pk={mapping['pk']}")
        return mapping["pk"]
    mapping = call(
        "/propertymappings/provider/scope/",
        "POST",
        {
            "name": DISPLAY_MAPPING_NAME,
            "scope_name": "profile",
            "description": "preferred_username carries the person's name, for Orion",
            "expression": DISPLAY_MAPPING_EXPRESSION,
        },
    )
    print(f"display mapping created: pk={mapping['pk']}")
    return mapping["pk"]


def find_app():
    for application in call("/core/applications/?page_size=200")["results"]:
        if application["slug"] == APP_SLUG:
            return application
    return None


display_mapping = ensure_display_mapping()

provider = find_provider()
if provider is None:
    provider = call(
        "/providers/oauth2/",
        "POST",
        {
            "name": PROVIDER_NAME,
            "authorization_flow": AUTHORIZATION_FLOW,
            "invalidation_flow": INVALIDATION_FLOW,
            "client_type": "confidential",
            "client_id": secrets.token_urlsafe(32),
            "client_secret": secrets.token_urlsafe(64),
            "property_mappings": [*MAPPINGS, display_mapping],
            "redirect_uris": [
                {
                    "matching_mode": "strict",
                    "url": f"https://{HOST}/oauth2/callback",
                    "redirect_uri_type": "authorization",
                }
            ],
            "signing_key": SIGNING_KEY,
            "grant_types": GRANT_TYPES,
            "include_claims_in_id_token": True,
            "sub_mode": "hashed_user_id",
            "issuer_mode": "per_provider",
            "access_code_validity": "minutes=5",
            "access_token_validity": "minutes=60",
        },
    )
    print(f"provider created: pk={provider['pk']} name={provider['name']}")
else:
    print(f"provider exists: pk={provider['pk']}")
    # Repair what an earlier version of this script created: a provider with no
    # grant types, or one still holding Authentik's unverified-email mapping.
    wanted = [mapping for mapping in GRANT_TYPES if mapping not in provider["grant_types"]]
    patch = {}
    if wanted:
        patch["grant_types"] = provider["grant_types"] + wanted
    mappings = [
        EMAIL_MAPPING if mapping == DEFAULT_EMAIL_MAPPING else mapping
        for mapping in provider["property_mappings"]
    ]
    if display_mapping not in mappings:
        mappings.append(display_mapping)
    if mappings != provider["property_mappings"]:
        patch["property_mappings"] = mappings
    if patch:
        provider = call(f"/providers/oauth2/{provider['pk']}/", "PATCH", patch)
        print(f"  repaired: {sorted(patch)}")
    print(f"  grant_types={provider['grant_types']}")

application = find_app()
if application is None:
    application = call(
        "/core/applications/",
        "POST",
        {
            "name": APP_NAME,
            "slug": APP_SLUG,
            "provider": provider["pk"],
            "meta_launch_url": f"https://{HOST}/",
            "policy_engine_mode": "any",
            "open_in_new_tab": False,
        },
    )
    print(f"application created: slug={application['slug']}")
else:
    print(f"application exists: slug={application['slug']}")

os.makedirs(os.path.dirname(OUT), exist_ok=True)
# Re-running must not sign everybody out: keep the cookie secret that is
# already in use, and only mint one when the file is new.
existing_cookie = ""
if os.path.exists(OUT):
    for line in open(OUT, encoding="utf-8"):
        match = re.match(r"^OAUTH2_PROXY_COOKIE_SECRET=(.+)$", line.strip())
        if match:
            existing_cookie = match.group(1)
# The issuer, named once and then ASKED of the provider rather than trusted.
#
# Authentik reports whichever hostname the request arrived on as the issuer, and this
# estate serves two brands off the same instance — `auth.innotel.us` and
# `auth.cerulean.innotel.us`. They are not aliases, so a value typed here (or hardcoded in
# the compose file, which is where this used to live) can name a different issuer than the
# one that signs the id_tokens: the login completes at the provider and the callback dies
# with a generic 500, after the person has signed in correctly.
#
# So the default is the estate's canonical host and the value is verified against the
# discovery document before it is written. A mismatch is a refusal, not a guess.

def verified_issuer(issuer: str) -> str:
    base = issuer.strip().rstrip("/") + "/"
    url = f"{base}.well-known/openid-configuration"
    try:
        with urllib.request.urlopen(url, timeout=30) as response:
            document = json.loads(response.read().decode())
    except Exception as error:  # noqa: BLE001 — a provider we cannot ask is not a value to guess
        raise SystemExit(f"could not read {url}: {error}")
    reported = document.get("issuer")
    if reported != base:
        raise SystemExit(
            f"{url} reports issuer {reported!r}, not {base!r}.\n"
            "  oauth2-proxy compares the id_token's `iss` to this value, so writing it "
            "would make every login finish at the provider and fail at the callback "
            "(HTTP 500, no message). Name the issuer the provider reports, or use the "
            "canonical host auth.innotel.us (platform-stack docs/identity-hosts.md)."
        )
    return base


ISSUER = verified_issuer(
    os.environ.get("ORION_OIDC_ISSUER", f"https://auth.innotel.us/application/o/{APP_SLUG}/")
)
lines = [
    "# Written by provision-authentik.py — the Orion NAS OIDC client.",
    f"OAUTH2_PROXY_CLIENT_ID={provider['client_id']}",
    f"OAUTH2_PROXY_CLIENT_SECRET={provider['client_secret']}",
    f"OAUTH2_PROXY_COOKIE_SECRET={existing_cookie or secrets.token_urlsafe(32)[:32]}",
    # What `--oidc-issuer-url` used to be in the compose file, and what oauth2-proxy now
    # reads from this environment instead (see deploy/sso/docker-compose.yml).
    f"OAUTH2_PROXY_OIDC_ISSUER_URL={ISSUER}",
]
with open(OUT, "w", encoding="utf-8") as handle:
    handle.write("\n".join(lines) + "\n")
os.chmod(OUT, 0o600)
print(f"wrote {OUT} with the client id, secret, cookie secret and the verified issuer")
print(f"issuer: {ISSUER}")
