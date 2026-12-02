"""Verify an HS256 JWT using this machine's clock. Standard library only.

Run inside a pod pinned to the node whose clock was skewed (clock-drill.sh jwt).
LEEWAY mirrors Spring Security's JwtTimestampValidator, whose default clock skew is 60 s.
"""
import base64, hashlib, hmac, json, os, time

def b64d(s: str) -> bytes:
    return base64.urlsafe_b64decode(s + "=" * (-len(s) % 4))

token, secret = os.environ["TOKEN"], os.environ["SECRET"].encode()
leeway = int(os.environ.get("LEEWAY", "0"))
head, body, sig = token.split(".")
expected = base64.urlsafe_b64encode(hmac.new(secret, f"{head}.{body}".encode(), hashlib.sha256).digest()).rstrip(b"=").decode()
if not hmac.compare_digest(sig, expected):
    raise SystemExit("INVALID signature")
claims = json.loads(b64d(body))
now = int(time.time())
print(f"node clock (UTC): {time.strftime('%Y-%m-%d %H:%M:%S', time.gmtime(now))}  leeway={leeway}s")
print(f"token iat={claims['iat']} nbf={claims['nbf']} exp={claims['exp']}  now-iat={now - claims['iat']}s")
if now + leeway < claims["nbf"]:
    print("REJECTED: token not valid yet (node clock is behind the issuer)")
elif now - leeway >= claims["exp"]:
    print("REJECTED: token expired (node clock is ahead of the issuer)")
else:
    print("ACCEPTED")
